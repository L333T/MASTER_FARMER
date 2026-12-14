local ui = require("ui")
local auto_attack = require("common/utility/auto_attack_helper")
local inventory = require("common/utility/inventory_helper")
local power_types = require("common/enums").power_type
local izi = require("common/izi_sdk")
local evade = require("common/utility/evade_helper")
local movement_handler = require("common/utility/movement_handler")
local vec3 = require("common/geometry/vector_3")
local nav = require("navigation")
local dungeon_travel = require("dungeon_travel")
local dungeon_rows, travel_race, all_dungeons = {}, nil, false
local profiles = require("profiles")
local decisions = require("decisions")
local catalog = require("spell_catalog")
local rotation_lists = require("rotation_lists")
local aoe_dispatch = require("aoe_dispatch")
local totem_order = require("totem_order")
local deployed_totems = totem_order.new()
local heal_catalog = {}
local activity = require("activity")
local function act(kind, text) return activity.set(kind, text, core.time()) end

local enabled = core.menu.checkbox(false, "auto_dungeon_enabled")
-- audit D7: the saved Start state must not restart a run after a reload or a
-- product reload (Zygor Forever clears its run flag the same way); Start, or
-- the launcher's Auto Load, starts it again.
enabled:set(false)
local auto_reply_enabled = core.menu.checkbox(false, "auto_dungeon_auto_reply")
local transfer = core.menu.checkbox(false, "auto_dungeon_transfer")
local flight = core.menu.text_input("auto_dungeon_flight", true)
local entrance = core.menu.text_input("auto_dungeon_entrance", true)
local healthstone = core.menu.text_input("auto_dungeon_healthstone", true)
local flask = core.menu.text_input("auto_dungeon_flask", true)
local supplies = core.menu.text_input("auto_dungeon_supply_objects", true)
local soulstone = core.menu.text_input("auto_dungeon_soulstone", true)
local follow_names = core.menu.text_input("auto_dungeon_follow_names", true)
local dps_rotation = core.menu.text_input("auto_dungeon_dps_rotation", true)
local healing_rotation = core.menu.text_input("auto_dungeon_healing_rotation", true)
local custom_rotation = core.menu.checkbox(false, "auto_dungeon_custom_rotation")
local health_limit = core.menu.slider_int(1, 100, 35, "auto_dungeon_health_limit")
local heal_limit = core.menu.slider_int(1, 100, 88, "auto_dungeon_heal_limit")
local hybrid_limit = core.menu.slider_int(1, 100, 45, "auto_dungeon_hybrid_limit")
local resource_limits = {}
for _, name in ipairs({"MANA", "RAGE", "ENERGY", "FOCUS", "RUNICPOWER", "MAELSTROM", "FURY", "INSANITY", "ESSENCE", "HOLYPOWER", "CHI", "SOULSHARDS", "LUNARPOWER"}) do
    if power_types and power_types[name] then
        resource_limits[#resource_limits + 1] = {
            name, power_types[name], core.menu.slider_int(0, 100, 0, "auto_dungeon_min_" .. name),
        }
    end
end

-- General / Resting tab settings (0.4.0)
local opt = {
    casting = require("spell_cast"),
    loot = core.menu.checkbox(true, "auto_dungeon_loot"),
    rest = core.menu.checkbox(true, "auto_dungeon_rest"),
    defend = core.menu.checkbox(true, "auto_dungeon_defend_self"),
    -- 0.7.0: rest after looting until these, then follow and attack again (new ids: the old
    -- "below" values of 70 do not apply)
    eat = core.menu.slider_int(50, 95, 60, "auto_dungeon_rest_eat_to"),
    drink = core.menu.slider_int(50, 95, 60, "auto_dungeon_rest_drink_to"),
    death_run = core.menu.checkbox(true, "auto_dungeon_death_run"),
    -- 0.28.0 (user): corpse run after a death outdoors; flee to the dungeon entrance, never fight back
    corpse_run = core.menu.checkbox(true, "auto_dungeon_corpse_run"),
    flee = core.menu.checkbox(true, "auto_dungeon_flee"),
    avoid_players = core.menu.checkbox(true, "auto_dungeon_avoid_enemy_players"),
    priest_wand = core.menu.checkbox(true, "auto_dungeon_priest_wand"),
    flee_best = {},
    loot_roll = core.menu.checkbox(true, "auto_dungeon_loot_roll"),
    loot_need = core.menu.checkbox(true, "auto_dungeon_loot_need"),
    -- 0.10.16 (user: "accept party invites", "auto set the tank to follow")
    accept_invites = core.menu.checkbox(false, "auto_dungeon_accept_invites"),
    accept_lfg = core.menu.checkbox(false, "auto_dungeon_accept_lfg"),
    follow_tank = core.menu.checkbox(false, "auto_dungeon_follow_tank"),
    -- 0.86.0 (user 2026-12-14: "Edit following logic to follow a DPS ..."): on by default
    follow_dps = core.menu.checkbox(true, "auto_dungeon_follow_dps"),
    healer_mana = core.menu.slider_int(0, 100, 40, "auto_dungeon_healer_dps_mana"),
    -- 0.12.0 (user: "Enable Interrupts" checkbox, on by default, saved)
    interrupts = core.menu.checkbox(true, "auto_dungeon_interrupts"),
    -- 0.21.0: fight back outside a dungeon; buff the party; queue for set dungeons
    fight_outside = core.menu.checkbox(true, "auto_dungeon_fight_back_outside"),
    buff_party = core.menu.checkbox(true, "auto_dungeon_buff_party"),
    queue_on = core.menu.checkbox(false, "auto_dungeon_queue_on"),
    queue = require("dungeon_queue").new(),
    smart_target = core.menu.checkbox(true, "auto_dungeon_smart_target"),   -- 0.22.0
    cc_helper = core.menu.checkbox(true, "auto_dungeon_cc_helper"),         -- audit 12-05, item 6
    -- 0.48.0: Casting tab tuning (defaults = the 0.47.0 constants)
    tune_aoe_threat = core.menu.slider_int(50, 100, 80, "auto_dungeon_tune_aoe_threat"),
    tune_learn = core.menu.checkbox(true, "auto_dungeon_tune_learn"),
    tune_forecast = core.menu.slider_int(50, 100, 80, "auto_dungeon_tune_forecast"),
    tune_kick_ms = core.menu.slider_int(0, 1000, 150, "auto_dungeon_tune_kick_ms"),
    tune_kick_danger = core.menu.slider_int(10, 90, 40, "auto_dungeon_tune_kick_danger"),
    tune_focus_switch = core.menu.checkbox(true, "auto_dungeon_tune_focus_switch"),
    -- 0.67.0: interrupts at a random point of the cast (on), Polymorph on an add (Mage, off), the combat leash (8 yd,
    -- the 0.65.0 value: user "Set the leash distance from tank to 8 yards")
    tune_kick_delay = core.menu.checkbox(true, "auto_dungeon_tune_kick_delay"),
    mage_poly = core.menu.checkbox(false, "auto_dungeon_mage_poly"),
    -- 0.71.0 (user: "Manage the players Mana Pool by using Rank 1 Blizzard and Arcane Explosion"): on by default
    mage_aoe_rank1 = core.menu.checkbox(true, "auto_dungeon_mage_aoe_rank1"),
    -- 0.68.0 (user: "Edit Leash distance from tank to 15 yards"): new id, so a saved 8 does not keep the old leash
    combat_leash = core.menu.slider_int(5, 30, 15, "auto_dungeon_combat_leash_15"),
    -- 0.53.0 (user: "if party is in combat but player health or mana is =< 20% then eat/drink before starting DPS")
    fight_rest = core.menu.slider_int(5, 50, 20, "auto_dungeon_fight_rest_below"),
    -- 0.54.0 (user: "Create a GUI checkbox to enable/disable 'Nova Packs'"): off by default
    nova_packs = core.menu.checkbox(false, "auto_dungeon_nova_packs"),
    -- 0.63.0 (user: "Spells tab ... as Zygor Questing"): the shared engine's Adaptive Rotation, and the tab itself
    adaptive = core.menu.checkbox(true, "auto_dungeon_adaptive"),
    spells_tab = require("spells_tab"),
}
local paused = false
local auto_reply = require("auto_reply").new(function()
    return auto_reply_enabled:get_state() == true
end)

local rotation_settings = require("rotation_store").new(
    core.menu.text_input("auto_dungeon_spec_priorities", true), core,
    type(MASTER_FARMER) == "table" and MASTER_FARMER.data_dir or nil)
local racial_enabled = core.menu.checkbox(true, "auto_dungeon_active_racials")
local slot_enabled = {}
for slot = 1, 19 do
    slot_enabled[slot] = core.menu.checkbox(false, "auto_dungeon_use_slot_" .. slot)
end

local spell_list, equipped, racials, buff_spells = {}, {}, {}, {}
local totem_slots, known_ids = {}, {}
local preferred_ranks = {}
local selectable_spells, selected_spells, selection_ranks = {}, {}, {}
local racial_ids = {}
for _, row in ipairs(profiles.racials) do racial_ids[row[1]] = true end

-- rotation_value, write_rotation, preferred_mode, valid_rotation_spell, normalize_rotation
-- and rotation live in rotation_lists.lua (audit S1-style split, DPS rotation prompt
-- 2026-12-01): main.lua was at the structure test's 185-local ceiling before this feature.
-- refresh_rotation() below re-points it at the current known_ids / selected_spells /
-- totem_slots / selection_ranks each time those are rebuilt.
local function rotation(key, group, defaults, legacy, editing)
    -- 0.63.0: the Buffs / Totems lists keep their own picks; every other list is the profile's automatic
    -- one (an old saved "my list" no longer applies), less the spells unticked on the Spells tab
    if editing or group == "buffs" or group == "totems" then
        return rotation_lists.rotation(key, group, defaults, legacy, editing)
    end
    local ids = rotation_lists.default_list(group, defaults or {})
    local kept = {}
    for _, id in ipairs(ids) do
        local row = selected_spells[id]
        if not (row and opt.spells_tab.off(row.name)) then kept[#kept + 1] = id end
    end
    return kept
end

local current_spec, current_class, current_key, defaults
local snapshot_at = 0
local roster_at = 0
local dungeon_level
local tab = "general"
local roster_names = {}
local next_tick, next_supply = 0, 0
local active_world = nil
local shutting_down = false

local api_errors = {}
-- audit 2026-12-01, item 5: IZI's cast_position is documented to return
-- (boolean, izi_cast_meta); aoe_dispatch.lua calls this when the queued position drifts
-- from the one requested, instead of silently discarding that second return value as
-- safe() always has. A live/manual-testing diagnostic only, never a gate on the cast.
-- Stashed on aoe_dispatch itself (set once below, outside update()) so update()'s own
-- ctx table can read it back through the aoe_dispatch upvalue it already has for
-- try_aoe, rather than needing a second file-scope name of its own - update() sits at
-- Lua's upvalue room already (test_auto_dungeon_structure.lua S1).
local function report_aoe_drift(requested, queued)
    local message = string.format("AoE cast queued at (%.1f,%.1f,%.1f), requested (%.1f,%.1f,%.1f)",
        queued.x or 0, queued.y or 0, queued.z or 0, requested.x, requested.y, requested.z)
    if not api_errors[message] then
        api_errors[message] = true
        if core.log_error then pcall(core.log_error, "[Auto Dungeon] " .. message) end
    end
end
local function safe(fn, ...)
    if type(fn) ~= "function" then return end
    local ok, value = pcall(fn, ...)
    if ok then return value end
    local message = tostring(value)
    if not api_errors[message] then
        api_errors[message] = true
        if core.log_error then pcall(core.log_error, "[Auto Dungeon] " .. message) end
    end
end

-- A method call on a game object that may have gone (audit P1: no closure
-- per call - this runs a few hundred times a tick).
local function unit(u, method, ...)
    local kind = type(u)
    if kind ~= "table" and kind ~= "userdata" then return nil end
    if safe(u.is_valid, u) ~= true then return nil end
    if method == "can_attack" or method == "get_melee_reach" or method == "get_threat_situation" or method == "is_behind" then
        local other = ...
        if (type(other) ~= "table" and type(other) ~= "userdata") or safe(other.is_valid, other) ~= true then return nil end
    end
    return safe(u[method], u, ...)
end
aoe_dispatch.report_drift = report_aoe_drift

local function alive(u)
    return unit(u, "is_dead_or_ghost") == false
end

local function distance(a, b)
    return (a.x-b.x)^2 + (a.y-b.y)^2 + (a.z-b.z)^2
end

local function hp(u)
    local max, health = unit(u, "get_max_health"), unit(u, "get_health")
    return max and max > 0 and health and health / max or 1
end

local function world()
    return tostring(safe(core.get_map_id)) .. ":" .. tostring(safe(core.get_instance_id))
end

local function interruptible(enemy)
    return (unit(enemy, "is_casting_spell") == true or unit(enemy, "is_channelling_spell") == true)
        and unit(enemy, "is_active_spell_interruptable") == true
end

local interrupt_spells, imbue_spells, defensive_spells = {}, {}, {}
local dispel_spells, resurrect_spells = {}, {}

-- party, enemies and follow geometry (field.lua, audit S1)
local field = require("field")
field.init({
    safe = safe, unit = unit, alive = alive, distance = distance, hp = hp,
    izi = izi, evade = evade, vec3 = vec3, follow_names = follow_names, heal_limit = heal_limit,
    has_interrupts = function() return #interrupt_spells > 0 end, interruptible = interruptible,
})

-- One line per reason, at most every 30 s.
local noted = {}
local function note(key, message)
    local now = safe(core.time) or 0
    if noted[key] and now - noted[key] < 30 then return end
    noted[key] = now
    safe(core.log, "[Auto Dungeon] " .. message)
    safe(opt.log.line, key, message)
end
-- 0.59.0 (user: "Add an Auto Dungeon session log saved to disk. Mage engine causing disconnection"): session_log.lua
-- writes scripts_log/auto_dungeon/session_*.log; send_rate.lua spaces the calls that could go out every frame
opt.log, opt.rate = require("session_log"), require("send_rate")
opt.log.bind({
    now = function() return core.time() end,
    clock = function()
        local t = safe(core.get_local_time)
        if type(t) ~= "table" then return nil end
        return string.format("%02d:%02d:%02d", tonumber(t.hour) or 0, tonumber(t.minute) or 0, tonumber(t.second) or 0)
    end,
    date = function()
        local t = safe(core.get_local_time)
        if type(t) ~= "table" then return nil end
        return string.format("%04d-%02d-%02d", tonumber(t.year) or 0, tonumber(t.month) or 0, tonumber(t.day) or 0)
    end,
    fs = {
        create_folder = function(folder) return core.create_log_folder(folder) end,
        create_file = function(file) return core.create_log_file(file) end,
        write = function(file, text) return core.write_log_file(file, text) end,
    },
})
opt.rate.bind(opt.log.count)
--- cancel our cast / channel, at most once per send_rate's cancel gap (it is a packet to the server)
function opt.cancel_spells(why)
    if not opt.rate.allow("cancel", core.time()) then return false end
    safe(opt.log.line, "cancel", tostring(why or "cancel_spells"))
    safe(core.input.cancel_spells)
    return true
end
-- 0.22.0: Target Selector ranking (smart_target.lua); the session override, never the user's settings
opt.smart = require("smart_target").new({
    load = function()
        return require("common/utility/ts_override_helper"), require("common/modules/target_selector")
    end,
    guid = function(u) return unit(u, "get_guid") end,
    log = function(message) note("smart_target", message) end,
})

-- Standing still for a cast: how long we hold before giving up on it, and how
-- long following then has the character to itself.
local HOLD_MAX, HOLD_BACKOFF = 1.5, 2.0
local hold_since, hold_blocked_until = nil, 0

-- Everything IZI checks (learned, usable, cooldown, GCD, resources, facing,
-- range, line of sight, immunity, current cast) except movement, which is ours
-- to handle. Nothing here touches movement.
local function eligible(spell, target, skip_facing, preempt)
    return spell and safe(spell.is_learned, spell) == true
        and safe(spell.is_castable_to_unit, spell, target, { skip_moving = true, skip_facing = skip_facing,
            skip_casting = preempt, skip_channeling = preempt }) == true
end

-- "cast" when a spell was queued, "holding" while movement is being stopped for
-- one that needs it, nil when nothing can be cast (following is left alone).
-- 0.9.5 MELEE SWING TIMER (swingtimer.lua, shared with Zygor Forever; the rotation engine asks
-- it too). It is fed from the combat log and told who we are every tick.
opt.NEXT_SWING = { ["Heroic Strike"] = true, ["Cleave"] = true, ["Maul"] = true, ["Raptor Strike"] = true }
opt.swing_pressed = {}
function opt.swing()
    if opt.swing_module == nil then
        local ok, st = pcall(require, "swingtimer")
        opt.swing_module = ok and type(st) == "table" and st or false
    end
    return opt.swing_module or nil
end

--- A saved-list spell in melee: a next-swing ability once per swing; a cast-time spell only
--- right after a swing or when it ends before the next. Heals and ranged casts are not held.
function opt.swing_allows(me, spell, id, target)
    local st = opt.swing()
    if not st or not target or unit(me, "can_attack", target) ~= true then return true end
    if opt.fleeing and opt.fleeing(target) then return true end     -- 0.17.0: a runner is cast at at once
    local role = profiles.select(current_class, current_spec)
    if role ~= "melee" and role ~= "hybrid" then return true end
    local here, there = unit(me, "get_position"), unit(target, "get_position")
    local reach = unit(me, "get_melee_reach", target) or 5
    if not here or not there or distance(here, there) > reach * reach then return true end
    local name = safe(core.spell_book.get_spell_name, id)
    if name and opt.NEXT_SWING[name] then return safe(st.queue_ok, me, opt.swing_pressed[name]) ~= false end
    local ms = safe(spell.cast_time_ms, spell)
    if type(ms) ~= "number" or ms <= 0 then return true end
    if current_class == 7 and current_spec == 263 then return safe(st.melee_filler_ok, me, ms / 1000) ~= false end
    return safe(st.cast_ok, me, ms / 1000) ~= false
end

opt.AREA = { ["Chain Lightning"] = true, ["Fire Nova"] = true, ["Cleave"] = true, ["Whirlwind"] = true,
    ["Thunder Clap"] = true, ["Multi-Shot"] = true, ["Volley"] = true, ["Blizzard"] = true, ["Flamestrike"] = true,
    ["Arcane Explosion"] = true, ["Consecration"] = true, ["Holy Wrath"] = true, ["Swipe"] = true, ["Hurricane"] = true,
    ["Rain of Fire"] = true, ["Blade Flurry"] = true }
-- 0.10.11 (user: "'Do not have active Fire totem' error message"): on WoW Forever Fire Nova
-- is a spell that explodes the Fire totem standing (Zygor Forever's class_spells checks the
-- same). Without one the client refuses it, so it is not sent. Totem slot 1 = Fire.
opt.NEEDS_FIRE_TOTEM = { ["Fire Nova"] = true }
function opt.fire_totem_up()
    local info = safe(core.spell_book.get_totem_info, 1)
    return type(info) == "table" and info.have_totem == true
end

--- 0.9.8: an area spell only where nothing unpulled stands (encounter.aoe_safe).
function opt.pull_safe(me, id, target)
    if opt.NEEDS_FIRE_TOTEM[safe(core.spell_book.get_spell_name, id) or ""] and not opt.fire_totem_up() then
        return false
    end
    if opt.immune_held and opt.immune_held(me, id, target) then return false end
    if opt.range_held and opt.range_held(me, id, target) then return false end
    if opt.interrupt_held and opt.interrupt_held(me, id) then return false end      -- 0.12.0
    if not opt.AREA[safe(core.spell_book.get_spell_name, id) or ""] then return true end
    return opt.aoe_check ~= nil and opt.aoe_check(unit(me, "can_attack", target) == true and target or me)
end

function opt.swing_sent(id)
    local name = safe(core.spell_book.get_spell_name, id)
    if name and opt.NEXT_SWING[name] then opt.swing_pressed[name] = core.time() end
end

--- 0.74.0 (user 2026-12-12: "Correct the issue player attempting to cast lower rank of ANY buff"): a buff spell
--- `id` aimed at a friendly unit is not sent while that unit holds the same buff at an equal or higher rank (any
--- caster), its group version, or another of its one-at-a-time group (buff_rank.lua: Ice Armor over Frost Armor ...)
function opt.buff_held(u, id, now)
    local name = safe(core.spell_book.get_spell_name, id)
    return require("buff_rank").held(unit, u, name, (buff_spells.rank_of or {})[id] or 0, buff_spells.rank_of, now,
        opt.log.event)
end
--- 0.84.0 (user 2026-12-14: "Check if players or self has better rank of the buff attempting to cast onto self or party
--- members, if a better rank exists then do not attempt to cast buff"): the rank check covers a self row, a cast on us,
--- AND a buff-family spell (spell_catalog buffs: every learned rank of a buff) aimed at a party member. Heals and HoTs are not
--- buff-family spells and keep their refresh.
function opt.buff_target(row, recipient, me, id)
    if (row and row.self) or recipient == me then return true end
    return type(buff_spells) == "table" and type(buff_spells.ranks) == "table" and buff_spells.ranks[id] ~= nil
end
local function cast(ids, target, me, now, allow, keep_moving)
    if not target then return nil end
    -- Moving: an eligible spell that can be cast on the move goes first, so the
    -- walk is not stopped for a cast-time spell while an instant is ready
    -- (audit D4; AGENTS: never stop movement for a spell castable on the move).
    if unit(me, "is_moving") == true then
        for _, id in ipairs(ids) do
            local row = selected_spells[id]
            local recipient = row and row.self and me or target
            local spell = (not allow or allow(id)) and safe(izi.spell, id)
            if not (row and row.self and unit(me,"buff_up",id) == true) and eligible(spell, recipient, true)
                and not (spell and opt.buff_held and opt.buff_target(row, recipient, me, id) and opt.buff_held(recipient, id, now))   -- 0.74.0 / 0.84.0
                and safe(spell.is_usable_while_moving, spell) == true
                and opt.swing_allows(me, spell, id, recipient) and opt.pull_safe(me, id, recipient)
                and opt.view_try(me, recipient, id, now)                 -- 0.56.0: not at a unit out of sight
                and opt.view_sent(me, recipient, now, opt.casting.target(spell, id, recipient, "Auto Dungeon rotation")) then
                opt.swing_sent(id)
                hold_since = nil
                return "cast"
            end
        end
    end
    for _, id in ipairs(ids) do
        local row = selected_spells[id]
        local recipient = row and row.self and me or target
        local spell = (not allow or allow(id)) and safe(izi.spell, id)
        if not (row and row.self and unit(me,"buff_up",id) == true) and eligible(spell, recipient, true)
            and not (spell and opt.buff_held and opt.buff_target(row, recipient, me, id) and opt.buff_held(recipient, id, now))   -- 0.74.0 / 0.84.0
            and opt.swing_allows(me, spell, id, recipient) and opt.pull_safe(me, id, recipient)
            and opt.view_try(me, recipient, id, now)                     -- 0.56.0: not at a unit out of sight
            and opt.casting.facing_ready(me, spell, id, recipient)
            and opt.casting.target_ready(me, recipient, id) then
            local mobile = safe(spell.is_usable_while_moving, spell) == true
            if mobile or (unit(me, "is_moving") == false and nav.release()) then
                local sent, reason = opt.casting.target(spell, id, recipient, "Auto Dungeon rotation")
                if reason == "preparing" then return "holding" end
                opt.view_sent(me, recipient, now, sent)
                if sent then
                    opt.swing_sent(id)
                    hold_since = nil
                    return "cast"
                end
            -- 0.56.0 (user: "ensures player is in range and LoS before stopping navigation to cast"): the walk
            -- is stopped only for a unit 2 yd inside the spell's range and in sight for 0.35 s (cast_view.lua)
            elseif not keep_moving and not mobile and now >= hold_blocked_until
                and opt.view_stop(me, recipient, spell, id, now) then
                hold_since = hold_since or now
                if now - hold_since <= HOLD_MAX then
                    nav.release()
                    return "holding"
                end
                hold_since, hold_blocked_until = nil, now + HOLD_BACKOFF
            end
        end
    end
    -- 0.76.0: nothing went out - a target past the range of every spell offered is walked in on (opt.range_short)
    if target ~= me and opt.range_short then opt.range_short(me, target, ids, now) end
    return nil
end

local function item_from(field)
    local id = tonumber(field:get_text())
    if id and id > 0 and id % 1 == 0 then return safe(izi.item, id) end
end

-- Consumables are used on the move: no movement is stopped for them. They are off the
-- global cooldown and need no line-of-sight ray (item_use_opts, live stub common/izi_sdk.lua).
local function use_item(item, emergency)
    return item and (safe(item.count, item) or 0) > 0
        and opt.casting.item(item, "Auto Dungeon consumable",
            { skip_gcd = emergency == true, skip_moving = true, check_los = false })
end

local function support_cast(ids, ally, me, now)
    local result = cast(ids, ally, me, now)
    if result == "holding" then next_supply = now end      -- finish it next tick
    return result ~= nil
end

-- 0.88.0 (user 2026-12-14: "Spell casting is not casting correctly Mage class"; logs 2026-12-14: Arcane Intellect sent to
-- one member 103 times in a 0.82.0 session, 15 in 6 minutes on 0.87.0 - every 3 s): a party buff that was sent but is
-- still not on the member BUFF_CHECK_S later counts a miss (out of range, out of sight, an aura id the game reports
-- differently ...). After BUFF_MISSES misses that buff waits BUFF_HOLD_S for that member, logged once as buff.miss.
opt.BUFF_CHECK_S, opt.BUFF_MISSES, opt.BUFF_HOLD_S = 2.5, 2, 60
opt.buff_tries = {}
function opt.buff_key(ally, name) return tostring(unit(ally, "get_guid")) .. "|" .. tostring(name) end
--- may `name` be sent to `ally` now? (up = buff_up now)
function opt.buff_allowed(ally, name, up, now)
    local key = opt.buff_key(ally, name)
    local e = opt.buff_tries[key]
    if not e then return true end
    if up == true then opt.buff_tries[key] = nil return true end
    if e.hold_until then
        if now < e.hold_until then return false end
        opt.buff_tries[key] = nil
        return true
    end
    if e.sent_at and now - e.sent_at >= opt.BUFF_CHECK_S then
        e.misses, e.sent_at = (e.misses or 0) + 1, nil
        if e.misses >= opt.BUFF_MISSES then
            e.hold_until = now + opt.BUFF_HOLD_S
            safe(opt.log.event, "buff.miss", { spell = name, target = unit(ally, "get_name"), misses = e.misses,
                hold_s = opt.BUFF_HOLD_S, yd = e.yd })
            return false
        end
    end
    return true
end
function opt.buff_sent(ally, name, now, yd)
    local key = opt.buff_key(ally, name)
    local e = opt.buff_tries[key] or {}
    e.sent_at, e.yd = now, yd
    opt.buff_tries[key] = e
end
local function support(me, members, origin, now)
    if now < next_supply then return false end
    next_supply = now + 3
    if current_key then
        for _, id in ipairs(rotation(current_key, "buffs", defaults)) do
            local buff = buff_spells[id]
            if buff then
                for _, ally in ipairs(buff.party and opt.buff_party:get_state() ~= false and members or { me }) do
                    -- 0.74.0 (user: "ensure player buffs all party members and keeps them active"): one of OUR ranks
                    -- with less than buff_rank.REFRESH_S left is renewed between pulls; a missing one is cast unless
                    -- the member holds a stronger buff of the same type
                    local up = alive(ally) and unit(ally, "buff_up", buff.auras)
                    local left = up == true and unit(ally, "buff_remains", buff.auras)
                    local fading = type(left) == "number" and left > 0 and left < require("buff_rank").REFRESH_S
                    local there = unit(ally, "get_position")
                    local yd = there and origin and math.floor(math.sqrt(distance(origin, there)) + 0.5) or nil
                    if ((up == false
                        and not require("buff_rank").held(unit, ally, buff.name, buff.rank, buff_spells.rank_of, now, opt.log.event))
                        or fading) and opt.buff_allowed(ally, buff.name, up, now)     -- 0.88.0
                        and support_cast({id}, ally, me, now) then
                        if not fading then opt.buff_sent(ally, buff.name, now, yd) end
                        safe(opt.log.event, "buff.cast", { spell = buff.name, id = id, rank = buff.rank,
                            target = unit(ally, "get_name"), renew_s = fading and math.floor(left) or nil, yd = yd })
                        return true
                    end
                end
            end
        end
    end
    local stone_spell, stone_aura = (soulstone:get_text() or ""):match("^(%d+)%s*[, ]%s*(%d+)$")
    if stone_spell then
        for _, ally in ipairs(decisions.party_tanks(members)) do
            if unit(ally, "buff_up", tonumber(stone_aura)) == false
                and not require("buff_rank").held(unit, ally, safe(core.spell_book.get_spell_name, tonumber(stone_aura)), 0, nil, now, opt.log.event)
                and support_cast({tonumber(stone_spell)}, ally, me, now) then return true end
        end
    end
    local item_id, aura = (flask:get_text() or ""):match("^(%d+)%s*[, ]%s*(%d+)$")
    if item_id and unit(me, "buff_up", tonumber(aura)) == false
        and use_item(safe(izi.item, tonumber(item_id))) then return true end
    local ids = {}
    for id in (supplies:get_text() or ""):gmatch("%d+") do ids[tonumber(id)] = true end
    if next(ids) == nil then return false end
    for _, object in ipairs(safe(core.object_manager.get_all_objects) or {}) do
        local id = unit(object, "get_npc_id")
        local guid = unit(object, "get_guid")
        if id and ids[id] and type(guid) == "string" and guid:match("^GameObject%-") then
            local pos = unit(object, "get_position")
            if pos and distance(origin, pos) <= 16 and nav.release()
                and unit(me, "is_moving") == false
                and safe(core.input.use_object, object) == true then
                next_supply = now + 20
                return true
            end
        end
    end
    return false
end

-- The status line it returns is shown as the current action.
local travel_state = nil
local function travel(origin, me)
    local fields = {}
    for value in (entrance:get_text() or ""):gmatch("[^,%s]+") do fields[#fields+1] = tonumber(value) or false end
    local map, x, y, z = fields[1], fields[2], fields[3], fields[4]
    if #fields ~= 4 or not (x and y and z) or math.abs(x) > 20000 or math.abs(y) > 20000
        or math.abs(z) > 20000 or not map or map < 0 or map % 1 ~= 0 then
        return "Waiting: the Entrance field needs map, X, Y, Z"
    end
    if map ~= 0 and map ~= 1 and map ~= 530 then
        return "Entrance field: the map must be 0 or 1 - stand there and press Save Current Position"
    end
    local destination = {map_id=map,x=x,y=y,z=z}
    local arrived = map == (safe(dungeon_travel.continent) or safe(core.get_map_id)) and distance(origin,destination) <= 25
    -- a trip that ended without arriving is retried with growing gaps (audit D3)
    local start, line
    start, travel_state, line = decisions.travel_retry(travel_state, table.concat(fields, ","), core.time(), arrived)
    if start then
        dungeon_travel.start_point(destination,unit(me,"get_race_id"),flight:get_text())
    end
    return line
end

local function known(id)
    local spell = safe(izi.spell, id)
    return spell and safe(spell.is_learned, spell) == true
end

local function refresh_rotation(me, now)
    if not alive(me) then
        current_class, current_spec, current_key, defaults = nil, nil, nil, nil
        spell_list, equipped, racials, buff_spells = {}, {}, {}, {}
        known_ids, selectable_spells, selected_spells, selection_ranks = {}, {}, {}, {}
        deployed_totems = totem_order.new()
        interrupt_spells, imbue_spells, preferred_ranks, defensive_spells = {}, {}, {}, {}
        opt.flee_best = {}
        dispel_spells, resurrect_spells = {}, {}
        rotation_lists.init({ known_ids = known_ids, racial_ids = racial_ids, selected_spells = selected_spells,
            totem_slots = totem_slots, selection_ranks = selection_ranks, buff_ids = {},
            custom_rotation = custom_rotation, rotation_settings = rotation_settings })
        return
    end
    local class, spec = unit(me, "get_class"), unit(me, "get_specialization_id")
    local assigned_role = unit(me,"get_group_role")
    if assigned_role == 1 then
        spec = ({[2]=65,[5]=257,[7]=264,[11]=105})[class] or spec
    elseif assigned_role == 0 then
        spec = ({[1]=73,[2]=66,[11]=104})[class] or spec
    elseif not profiles.known_spec(spec) then
        -- Forever answers no usable spec id: read the talent trees instead
        local points = {}
        for tab = 1, 3 do
            local info = safe(core.game_ui.get_talent_tab_info, tab)
            points[tab] = type(info) == "table" and tonumber(info.points_spent) or 0
        end
        spec = profiles.spec_from_talents(class, points) or spec
    end
    if class == 7 and spec ~= 262 and spec ~= 263 and spec ~= 264 then
        if current_class == class and current_spec == 263 and now < snapshot_at then return end
        if known(17364) then spec = 263 end
    end
    -- 0.8.0: queued as Damage with healer talents - play the class's damage spec
    if assigned_role == 2 then
        spec = ({[65]=70, [256]=258, [257]=258, [264]=262, [105]=102})[spec] or spec
    end
    local key = tostring(class or 0) .. "/" .. tostring(spec or 0)
    if key == current_key and now < snapshot_at then return end
    current_class, current_spec, current_key = class, spec, key
    snapshot_at = now + 10
    -- 0.67.0 (audit R1): the Mage's talent tree (most points: 1 Arcane, 2 Fire, 3 Frost; nil under 1 point) orders
    -- the engine's damage spells by spec (quest_rotation.set_mage_tree)
    if class == 8 then
        local tree, most = nil, 0
        for tab = 1, 3 do
            local info = safe(core.game_ui.get_talent_tab_info, tab)
            local n = type(info) == "table" and tonumber(info.points_spent) or 0
            if n > most then tree, most = tab, n end
        end
        safe(require("quest_rotation").set_mage_tree, tree)      -- the same module as encounter.rotation (declared below)
    end
    defaults = profiles.defaults(class, spec)
    local spell_book = core.spell_book
    local book, seen, gear, available, learned_ids = {}, {}, {}, {}, {}
    local visited, highest_by_base = {}, {}
    local function scan(value)
        if type(value) == "table" and not visited[value] then
            visited[value] = true
            for key, entry in pairs(value) do
                if type(entry) == "boolean" then
                    if entry then scan(key) end
                else
                    scan(entry)
                end
            end
        elseif type(value) == "number" and value > 0 and not seen[value] then
            seen[value] = true
            if known(value) then
                local base = safe(spell_book.get_base_spell_id, value)
                if not base or base == 0 then base = value end
                highest_by_base[base] = math.max(value, highest_by_base[base] or 0)
                learned_ids[value] = true
                book[#book + 1] = {id = value, name = safe(spell_book.get_spell_name, value) or tostring(value)}
            end
        end
    end
    scan(safe(spell_book and spell_book.get_spells))
    preferred_ranks = {}
    local function rank_is_learned(id)
        return learned_ids[id] or known(id)
    end
    if class == 7 then
        for _, base in ipairs({403, 8042, 8050, 8512, 8075, 5675}) do
            local rank = profiles.highest_shaman_rank(base, rank_is_learned)
            if rank then
                for _, id in ipairs(profiles.shaman_ranks(base)) do preferred_ranks[id] = rank end
            end
        end
    end
    local function best_rank(id)
        if class == 7 and id == 8232 then
            return profiles.highest_shaman_rank(id, rank_is_learned) or id
        end
        return preferred_ranks[id] or highest_by_base[id] or id
    end
    local function learned_ranks(ids)
        local result = {}
        for _, id in ipairs(ids) do
            local rank = best_rank(id)
            if learned_ids[rank] or known(rank) then result[#result + 1] = rank end
        end
        return result
    end
    local interrupts, imbues = profiles.utility(class, spec)
    interrupt_spells, imbue_spells = learned_ranks(interrupts), learned_ranks(imbues)
    -- 0.10.18 (user: "ensure Rank 1 Earth Shock is being used to interrupt"): the interrupt
    -- is Rank 1 (8042) - its job is stopping the cast, and Rank 1 costs the least mana. If
    -- the client reports Rank 1 unlearned, the lowest learned rank. The rotation's damage
    -- Earth Shock keeps the highest rank (preferred_ranks).
    if class == 7 then
        local list = {}
        for _, id in ipairs(interrupts) do
            local rank = id == 8042 and profiles.lowest_shaman_rank(id, rank_is_learned) or best_rank(id)
            if rank and rank_is_learned(rank) then list[#list + 1] = rank end
        end
        interrupt_spells = list
    end
    -- party dispels by debuff type (I1) and out-of-combat resurrection (I4)
    local buff_type = (require("common/enums") or {}).buff_type or {}
    dispel_spells = {}
    for _, row in ipairs(profiles.dispels[class] or {}) do
        local rank = best_rank(row[1])
        if rank_is_learned(rank) then
            local types = {}
            for _, name in ipairs(row[2]) do if buff_type[name] ~= nil then types[buff_type[name]] = true end end
            if next(types) then dispel_spells[#dispel_spells + 1] = { id = rank, types = types } end
        end
    end
    resurrect_spells = learned_ranks(profiles.resurrects[class] or {})
    defensive_spells = {}
    for _, row in ipairs(profiles.defensives[class] or {}) do
        local rank = best_rank(row[1])
        if rank_is_learned(rank) then defensive_spells[#defensive_spells + 1] = {rank, row[2]} end
    end
    -- 0.28.0: the learned rank of every family flee.lua may cast for this class
    opt.flee_best = {}
    for _, row in ipairs(require("flee").RULES[class] or {}) do
        local rank = best_rank(row.family)
        if rank_is_learned(rank) then opt.flee_best[row.family] = rank end
    end
    totem_slots = {}
    if class == 7 then
        for _, row in ipairs(book) do
            totem_slots[row.id] = profiles.totem_slot(row.id)
                or profiles.totem_slot(safe(spell_book.get_base_spell_id, row.id))
        end
    end
    for group, ids in pairs(defaults) do
        local learned = {}
        for _, id in ipairs(ids) do
            local candidate = best_rank(id)
            if known(candidate) then
                if not learned_ids[candidate] then
                    learned_ids[candidate] = true
                    book[#book + 1] = {id = candidate, name = safe(spell_book and spell_book.get_spell_name, candidate) or tostring(candidate)}
                end
                learned[#learned + 1] = candidate
                if group == "totems" then totem_slots[candidate] = profiles.totem_slot(id) end
            end
        end
        defaults[group] = learned
    end
    table.sort(book, function(a, b) return a.name == b.name and a.id < b.id or a.name < b.name end)
    for _, row in ipairs(unit(me, "get_equipped_items") or {}) do
        local slot = row.slot_id
        local id = slot_enabled[slot] and unit(row.object, "get_item_id")
        local spell = id and safe(core.quests and core.quests.get_item_spell, id)
        if spell and spell.spell_id and spell.spell_id > 0 then
            gear[#gear + 1] = {id = id, slot = slot, spell = spell.spell_id,
                name = unit(row.object, "get_name") or tostring(id)}
        end
    end
    table.sort(gear, function(a, b) return a.slot < b.slot end)
    for _, racial in ipairs(profiles.racials) do
        if known(racial[1]) then
            available[#available + 1] = {id = racial[1], rule = racial[2],
                name = safe(core.spell_book.get_spell_name, racial[1]) or tostring(racial[1])}
        end
    end
    spell_list, equipped, racials, known_ids = book, gear, available, learned_ids
    heal_catalog = decisions.heal_catalog(class, book)
    local healing = {}
    for _, row in ipairs(heal_catalog) do healing[row.id] = true end
    local definitions = require("data/class_spells")
    local class_key = definitions.class_key(class)
    local ranks = class_key and require("data/tbc_spells/" .. class_key:lower()) or {}
    selectable_spells, selected_spells, selection_ranks = catalog.build(book,
        definitions.for_class(class), ranks, function(id)
            -- SPELL_ATTR0_PASSIVE is also used by the bundled combat engine.
            -- The live host has no common/spell_attributes runtime module.
            -- The catalog allowlist excludes professions and noncombat abilities.
            local blocked = safe(spell_book.spell_has_attribute, id, 0, 0x40) == true
            local description = safe(spell_book.get_spell_description, id) or ""
            local rank = tonumber(description:match("[Rr]ank%s+(%d+)"))
            return blocked, rank, safe(spell_book.get_base_spell_id, id)
        end, healing)
    buff_spells = catalog.buffs(book, definitions.for_class(class), ranks)
    for _, row in ipairs(selectable_spells) do
        if class == 7 and row.section == "totems" then totem_slots[row.id] = row.slot end
    end
    rotation_lists.init({ known_ids = known_ids, racial_ids = racial_ids, selected_spells = selected_spells,
        totem_slots = totem_slots, selection_ranks = selection_ranks,
        buff_ids = buff_spells,
        custom_rotation = custom_rotation, rotation_settings = rotation_settings })
    local highest = {}
    for _, row in ipairs(selectable_spells) do
        if not highest[row.name] then highest[row.name] = row.id end
    end
    local buff_best = {}
    for _, row in ipairs(buff_spells.list or {}) do buff_best[row.name] = row.id end
    for group, ids in pairs(defaults) do
        local filtered, seen = {}, {}
        for _, id in ipairs(ids) do
            local name = safe(spell_book.get_spell_name, id)
            local best = (group == "buffs" and buff_best or highest)[name]
            if best and not seen[best] and rotation_lists.valid_rotation_spell(group,best) then
                filtered[#filtered+1], seen[best] = best, true
            end
        end
        defaults[group] = group == "totems" and catalog.totems(filtered,totem_slots) or filtered
    end
end

local function use_combat_extras(me, target, origin, now, use_legacy_racials)
    if not target or unit(me, "is_in_combat") ~= true then return end
    if use_legacy_racials and racial_enabled:get_state() then
        local pos = unit(target, "get_position")
        for _, racial in ipairs(racials) do
            if (racial.rule == "burst" or (racial.rule == "survival" and hp(me) * 100 < health_limit:get())
                or (racial.rule == "melee" and pos and distance(origin, pos) <= 36))
                and cast({racial.id}, me, me, now) then return true end
        end
    end
    for _, item in ipairs(equipped) do
        if slot_enabled[item.slot]:get_state() then
            local worn = unit(me, "get_item_at_inventory_slot", item.slot)
            if worn and unit(worn.object, "get_item_id") == item.id
                and safe(core.spell_book.is_item_usable, item.id) == true then
                local handle = safe(izi.item, item.id)
                if opt.casting.item(handle, "Auto Dungeon equipment") then return true end
            end
        end
    end
end

local last_swing_target, swing_after, chase_guid, behind_after
local function melee_attack(me, target, now)
    local id = unit(target, "get_guid")
    local attack_type = auto_attack.ATTACK_TYPE and auto_attack.ATTACK_TYPE.MELEE
    if not id or not attack_type or unit(me, "is_mounted") ~= false then return end
    local selected = unit(unit(me, "get_target"), "get_guid") == id
    -- 0.10.2: the client's own "auto attack is on" (game_object:is_auto_attacking); a swing
    -- already running is not sent again, a stopped one is restarted within 1 s
    local on = unit(me, "is_auto_attacking")
    if on == nil then on = safe(auto_attack.is_auto_attacking, auto_attack, me) end
    if selected and on == true then last_swing_target = id return end
    if id == last_swing_target and now < (swing_after or 0) then return end
    last_swing_target, swing_after = id, now + 1
    if not selected then safe(core.input.set_target, target) end
    safe(auto_attack.start_attack, auto_attack, target, attack_type)
end

-- 0.10.0 (user: "Enhancement: follow the tank within 8 yd, get within 4 yd of enemies").
-- A large mob (melee reach over 6 yd) cannot be approached to 4 yd of its centre.
function opt.melee_reach(me, target)
    local reach = unit(me, "get_melee_reach", target) or 5
    if current_class == 7 and current_spec == 263 then
        return reach <= 6 and math.min(reach, 4) or reach - 1
    end
    return reach
end

--- True while the walk behind enemy `guid` is under way.
local function encounter_stepping(guid)
    return guid ~= nil and opt.behind_walk == guid and nav.chasing() == true
end

-- runner: the target is fleeing (encounter.fleeing) - chased further, re-planned as it runs
local function chase_melee(me, target, leader, origin, safe_point, now, key, leashed, runner)
    local pos = unit(target, "get_position")
    if not pos then nav.end_chase() return false end
    local d2 = distance(origin, pos)
    local guid = unit(target, "get_guid")
    if nav.chasing() and chase_guid ~= guid and not nav.release() then return true end
    chase_guid = guid
    if not nav.chasing() then opt.behind_walk = nil end          -- that walk has ended
    local reach = opt.melee_reach(me, target)
    local ally_pos = unit(leader, "get_position")
    local on_me = unit(unit(target, "get_target"), "get_guid") == unit(me, "get_guid")
    if d2 < reach * reach and (not leashed or (ally_pos and distance(origin, ally_pos) <= 100)) then
        -- audit I3: in front of a mob that is on somebody else - one step behind
        -- it (parries, frontal cleaves); at most every 4 s so it cannot loop
        -- 0.10.3 (user: smoother walking behind enemies): one re-aimed walk until we are
        -- behind (3 s at most); it used to be stopped on the very next update
        local stepping = encounter_stepping(guid) and now < (behind_after or 0) - 1
        local behind = not on_me and not leashed and not runner and (stepping or now >= (behind_after or 0))
            and unit(me, "is_behind", target) == false
            and decisions.behind_point(pos, unit(target, "get_rotation"), reach)
        if behind and safe_point(behind.x, behind.y, behind.z) then
            if not stepping then behind_after = now + 4 end
            if nav.follow(origin, behind, safe_point, now, nil, true) then
                opt.behind_walk = guid
                return true
            end
        end
        opt.behind_walk = nil
        if not nav.release() then return true end
        melee_attack(me, target, now)
        return false
    end
    local goal = pos
    if not leashed and not runner and not on_me then
        local behind = decisions.behind_point(pos, unit(target, "get_rotation"), reach)
        if behind and safe_point(behind.x, behind.y, behind.z) then goal = behind end
    end
    -- a point behind moves whenever the enemy turns: re-aim one walk at it (within 15 yd)
    -- instead of stopping and planning a new path each time
    if goal ~= pos and d2 > (reach + 3) ^ 2 and d2 <= 15 * 15
        and nav.follow(origin, goal, safe_point, now, nil, true) then
        return true
    end
    if leashed then
        goal = profiles.melee_follow_point(origin, pos, ally_pos, reach,
            function(point) return safe_point(point.x, point.y, point.z) end)
    end
    if d2 > (runner and 45 * 45 or 900) or not goal or not safe_point(goal.x, goal.y, goal.z) then
        nav.end_chase()
        return false
    end
    -- the last yards of an Enhancement approach: a route can end a little short of 4 yd, so a
    -- straight step (AXIOM move_direct, for a clear final yard or two) closes it
    if current_class == 7 and current_spec == 263 and d2 <= (reach + 3) ^ 2 and not nav.owns_movement()
        and not nav.movement_pending() and safe_point(pos.x, pos.y, pos.z) then
        local back = math.sqrt(d2)
        local step = back > 0 and (back - reach * 0.75) / back or 0
        if nav.direct(vec3.new(origin.x + (pos.x - origin.x) * step, origin.y + (pos.y - origin.y) * step, pos.z)) then
            return true
        end
    end
    local function valid()
        if not alive(target) or unit(target, "get_guid") ~= guid
            or unit(me, "can_attack", target) ~= true then return false end
        -- a mob on this character is chased too (Fight back), not only the leader's
        if unit(leader, "is_in_combat") ~= true and unit(me, "is_in_combat") ~= true then return false end
        local ally = unit(leader, "get_position")
        if leashed and (not ally or distance(ally, goal) > 100) then return false end
        local current = unit(target, "get_position")
        -- a runner keeps moving: the chase re-plans as it goes (nav.move chase)
        return current and distance(current, pos) <= (runner and 225 or 64)
    end
    return nav.move(origin, goal, safe_point, now, key, core.time, world, nil, nil, valid, nil, true)
        or nav.chasing()
end

local encounter = { rotation = require("quest_rotation") }
-- 0.64.0 (user: "Remove Mage Engine logic, Move any logic that is not wired to Mage Engine to the Rotation tab"):
-- the Mage engine is gone; its two settings that never needed it (area-spell pull wait, Set Talents) are
-- rotation_options.lua, on the Spells tab's Rotation group under their saved ids
encounter.rotation_options = require("rotation_options")
encounter.supplies = require("mage_supplies")
nav.on_event = function(name, info) return encounter.nav_event(name, info) end   -- 0.83.0: follow audit M9
encounter.wand_pick = require("wand_pick")
encounter.enemy_scan = require("enemy_scan")
encounter.mage_aoe = require("mage_aoe")            -- 0.71.0: Rank 1 area spells, complete Blizzard channels
encounter.ranks = require("mage_ranks")             -- 0.75.0: mana-aware Mage spell ranks
encounter.mage_rotation = require("mage_rotation")  -- 0.79.0: the Polestar Party Mage rotation
encounter.scrolls = require("scrolls")              -- 0.79.0: Polestar Party's scroll use
encounter.tactics = require("party_tactics")      -- 0.70.0: shared kicks, enemy prediction, sight-aware picks
encounter.rotation_options.options(core.menu)
-- 0.13.0 (user: "a Navigation tab with the same logic as Zygor Forever's"): destinations.lua
encounter.destinations = require("destinations")
encounter.destinations.init({
    nav = nav, unit = unit, alive = alive,
    now = function() return core.time() end,
    me = function() return safe(izi.me) end,
    position = function() return unit(safe(izi.me), "get_position") end,
    visible = function() return safe(core.object_manager.get_visible_objects) end,
    continent = function() return safe(dungeon_travel.continent) end,
    -- get_world_pos_from_map_pos returns the world x / y and the continent id (live stub core.lua)
    world_pos = function(map, x, y)
        local ok, point, continent = pcall(core.game_ui.get_world_pos_from_map_pos, map,
            require("common/geometry/vector_2").new(x, y))
        if ok and type(point) == "table" and type(point.x) == "number" then return point, continent end
    end,
    side_code = function()
        return dungeon_travel.faction_side() or (dungeon_travel.sides or {})[unit(safe(izi.me), "get_race_id")]
    end,
    side = function()
        local code = dungeon_travel.faction_side() or (dungeon_travel.sides or {})[unit(safe(izi.me), "get_race_id")]
        return code == "A" and "alliance" or code == "H" and "horde" or nil
    end,
})
opt.aoe_check = function(center) return encounter.aoe_safe(center) end

--- 0.7.0: dead in a dungeon - release and run back in (deathrun.lua).
local death_run = require("deathrun").new({
    now = function() return core.time() end,
    release_spirit = function() safe(core.input and core.input.release_spirit) end,
    corpse_position = function() return safe(core.game_ui and core.game_ui.get_corpse_position) end,
    walk = function(goal, done, same_map)
        return nav.travel(goal, core.time(), done, same_map, nil, nil, nav.ENTRANCE_ROADS)
    end,
    direct = function(spot) return nav.direct(vec3.new(spot.x, spot.y, spot.z), nil, true) end,   -- the portal step
    stop = function() nav.release() end,
    read = function(file) return safe(core.read_data_file, file) end,
    write = function(file, text)
        safe(core.create_data_folder, "master_farmer")
        safe(core.create_data_folder, "master_farmer/products")
        safe(core.create_data_folder, "master_farmer/products/auto_dungeon")
        -- 0.67.0 (audit A2): write_data_file APPENDS - only after create_data_file emptied the file (live stub core.lua)
        if safe(core.create_data_file, file) == true then
            safe(core.write_data_file, file, text)
        else
            note("deathrun_save", "Death-run data not saved: " .. tostring(file) .. " could not be created.")
        end
    end,
    log = function(message) note("deathrun", message) end,
})
encounter.deaths = death_run

--- 0.28.0 (user: "Add Corpse run"): died outdoors - release, run to the corpse, resurrect there.
encounter.corpse = require("corpse_run").new({
    now = function() return core.time() end,
    release_spirit = function() safe(core.input and core.input.release_spirit) end,
    corpse_position = function() return safe(core.game_ui and core.game_ui.get_corpse_position) end,
    delay = function() return safe(core.game_ui and core.game_ui.get_resurrect_corpse_delay) end,
    retrieve = function() safe(core.input and core.input.resurrect_corpse) end,
    walk = function(goal, done, same_map)
        return nav.travel(goal, core.time(), done, same_map)
    end,
    stop = function() nav.release() end,
    log = function(message) note("corpsrun", message) end,
})

--- One corpse-run tick. Returns the status line while it owns the character, and true as a second value
--- on the tick the character is alive again after it. A death run (a death inside a dungeon) comes first.
function encounter.corpse_run(me, instance)
    if not me or encounter.deaths.active() then return nil end
    local ghost = unit(me, "is_ghost") == true
    local dead = not ghost and unit(me, "is_dead_or_ghost") == true
    if ghost then nav.trip_active() end                    -- a trip AXIOM never started is dropped
    return encounter.corpse.tick({ dead = dead, ghost = ghost, pos = unit(me, "get_position"),
        map = safe(dungeon_travel.continent) or safe(core.get_map_id),
        in_instance = instance == "party" or instance == "raid" })
end

--- The line, ring and distance to the corpse while the ghost runs back (core.graphics, live stub).
function encounter.draw_corpse()
    local corpse = encounter.corpse.target()
    local me = corpse and safe(izi.me)
    local pos = me and unit(me, "get_position")
    if not pos then return end
    local to = vec3.new(corpse.x, corpse.y, corpse.z)
    local from = vec3.new(pos.x, pos.y, pos.z)
    local color = require("common/color")
    local gold = color.new(255, 255, 0, 200)
    safe(core.graphics.line_3d, from, to, gold, 2)
    safe(core.graphics.circle_3d, to, 5, gold, 2)
    local screen = safe(core.graphics.w2s, to)
    if screen then
        local yards = math.floor(math.sqrt((pos.x - corpse.x) ^ 2 + (pos.y - corpse.y) ^ 2) + 0.5)
        safe(core.graphics.text_2d, string.format("%d yards", yards), screen, 16, color.new(255, 255, 255, 255), true)
    end
end

--- 0.28.0 (user: "Use all available defensive spells when running to dungeon entrance ... Never fight back
--- keep player fleeing"): while a dungeon trip walks, keep the class armor / shield auras up, cast the class
--- defensives and escapes (flee.lua) and never attack. The walk is AXIOM's and is never stopped here.
local flee_state = {}
local flee_api = {
    best = function(family) return opt.flee_best[family] end,
    buffed = function(family)
        local ids, best = { family }, opt.flee_best[family]
        if best and best ~= family then ids[2] = best end
        if unit(flee_state.me, "buff_up", ids) == true then return true end
        -- 0.74.0: any rank of it at least as strong (also an unlisted Forever id), or another armor of its group
        return opt.buff_held(flee_state.me, best or family, flee_state.now or 0) == true
    end,
    ready = function(id) return eligible(safe(izi.spell, id), flee_state.me, true) end,
    cast = function(id) return cast({ id }, flee_state.me, flee_state.me, flee_state.now, nil, true) == "cast" end,
}
local flee_module
function encounter.flee(me, now)
    if unit(me, "is_on_taxi") == true or unit(me, "is_mounted") == true then return nil end
    if unit(me, "is_casting_spell") == true or unit(me, "is_channelling_spell") == true then return nil end
    refresh_rotation(me, now)                       -- the class and its learned ranks
    local origin = unit(me, "get_position")
    if not origin or not current_class then return nil end
    flee_module = flee_module or require("flee").new(flee_api)
    local guid = unit(me, "get_guid")
    local _, _, _, _, threats = field.observe_enemies(guid and { [guid] = true } or {}, origin, nil, guid)
    local attackers, nearest = 0, nil
    for _, row in ipairs(threats or {}) do
        local pos = row.victim and unit(row.unit, "get_position")
        if pos then
            attackers = attackers + 1
            local yards = math.sqrt(distance(origin, pos))
            if not nearest or yards < nearest then nearest = yards end
        end
    end
    local facing
    local goal, rotation = safe(dungeon_travel.goal), unit(me, "get_rotation")
    if goal and type(rotation) == "number" and type(goal.x) == "number" then
        local heading = math.atan2(goal.y - origin.y, goal.x - origin.x)
        facing = (heading - rotation + math.pi) % (2 * math.pi) - math.pi
    end
    local max_mana = unit(me, "get_max_power", 0)
    local mana = max_mana and max_mana > 0 and (unit(me, "get_power", 0) or 0) / max_mana or 1
    flee_state.me, flee_state.now = me, now
    local done = flee_module.tick({ class = current_class, now = now, hp = hp(me), mana = mana,
        in_combat = unit(me, "is_in_combat") == true, mounted = false, attackers = attackers,
        nearest = nearest, facing = facing })
    if done then note("flee", "Fleeing: " .. done) end
    return done
end

function encounter.death_run(me, instance)
    if not me or not opt.death_run:get_state() then return nil end
    local in_instance = instance == "party" or instance == "raid"
    -- 0.9.2: the continent (or the instance's map id), not the zone map
    local pos, map = unit(me, "get_position"), safe(dungeon_travel.continent) or safe(core.get_map_id)
    local ghost = unit(me, "is_ghost") == true
    local dead = not ghost and unit(me, "is_dead_or_ghost") == true
    if not dead and not ghost then
        death_run.track(pos, unit(me, "get_rotation"), map, in_instance)
    end
    local ctx = { dead = dead, ghost = ghost, pos = pos, map = map, in_instance = in_instance }
    if dead and in_instance then
        local members = field.party(me, instance == "raid")
        for i = 2, #(members or {}) do
            if alive(members[i]) then ctx.party_alive = true end
        end
        ctx.party_fighting = encounter.party_fighting(members, pos or { x = 0, y = 0, z = 0 })
    end
    if ghost then
        local values = {}
        for value in (entrance:get_text() or ""):gmatch("[^,%s]+") do values[#values + 1] = tonumber(value) end
        if #values == 4 then ctx.field = { map_id = values[1], x = values[2], y = values[3], z = values[4] } end
        nav.trip_active()                              -- a trip AXIOM never started is dropped
    end
    return death_run.tick(ctx)
end


--- 0.87.0: the followed DPS's target once it fights - alive, attackable by us and already in combat (never a pull)
function encounter.followed_fight(me, followed)
    if unit(followed, "is_in_combat") ~= true then return nil end
    local target = unit(followed, "get_target")
    if not alive(target) or unit(me, "can_attack", target) ~= true or unit(target, "is_in_combat") ~= true then return nil end
    note("followed_fight", "The DPS we follow is fighting: attacking its target.")
    return target
end
-- 0.86.0: the DPS of our own kind to follow (dps_follow.lua), or nil (box off, we are a tank, none in the party)
encounter.dps_follow = require("dps_follow")
-- 0.87.0 (follow audit M5): field.follow_point asks AXIOM whether a stand spot is walkable and on the leader's floor
field.spot_check = function(point, floor_z) return nav.spot_ok(point, floor_z) end
function encounter.dps_leader(me, members, origin)
    if opt.follow_dps:get_state() ~= true then return nil end
    for _, ally in ipairs(members or {}) do encounter.dps_follow.observe(unit, alive, ally) end
    local kind = encounter.dps_follow.own_kind(profiles.select(current_class, current_spec))
    return encounter.dps_follow.pick(unit, alive, members, origin, kind, unit(me, "get_guid"))
end
function encounter.track_tank(leader, assigned, now)
    leader, encounter.last_tank = decisions.track_tank(leader, assigned, encounter.last_tank, now)
    return leader
end

-- 0.51.0 (user 2026-12-06: "leash the player distance from the party, keep the player within 15 yards of the
-- party members"): was 20 yd. The same 15 yd as the follow window's far edge (decisions.FOLLOW_MAX_YD).
-- 0.65.0 (user: "Set the leash distance from tank to 8 yards"): was 15 yd; the follow window is 5 - 8 yd with it
encounter.COMBAT_LEASH_YD = 15      -- 0.68.0 (user): 15 yd (was 8). 0.37.0: farthest a ranged / healer character stands from the tank in combat
-- 0.78.0 (user 2026-12-12: "Allow a 2 yard leash allowance, to keep player from having small jitter movements"):
-- a standing character starts a follow walk only 2 yd past the follow range (0.34.0 had made the limit hard: 0)
encounter.FOLLOW_SLACK = 2
-- 0.50.0 (user 2026-12-06: "player movement jitters forward, allow the player to move within a range from
-- the party"): the follow window is a band. A standing character starts a walk only past `maximum`; the
-- walk aims near `minimum` and goes on (re-aimed as the tank moves) until we are within the hold distance,
-- FOLLOW_HOLD_YD past `minimum`. The walk used to stop at maximum - 2 (15 -> 13 yd): a 2 yd step,
-- then a stand until 15 again, then the next step - the forward jitter.
encounter.FOLLOW_HOLD_YD = 1
--- The distance a follow walk closes to: FOLLOW_HOLD_YD past `minimum`, and always at least
--- nav.MIN_MOVE_YD short of `maximum` (where a walk starts), so no walk is a nudge.
function encounter.follow_hold(minimum, maximum)
    return math.max(0, math.min(minimum + encounter.FOLLOW_HOLD_YD, maximum - nav.MIN_MOVE_YD))
end
-- 0.59.0: a ranged character in a fight starts the "stay near the tank" walk only LEASH_SLACK_YD past the leash
-- (AXIOM ends a walk up to 5 yd from its goal - a catch-up stopping at 11 yd started again at once)
encounter.LEASH_SLACK_YD = 4
-- 0.61.0 (user: "falling behind the tank"; log: nav_stop=29-60 per 5 s at each pull): a ranged / healer
-- character past the combat leash walks back to the tank (the catch-up below update's range positioning); the
-- fight's "stop the follow walk for a target in reach" rule stopped that walk every other tick. This walk is
-- kept until we are inside the leash again.
function encounter.leash_walk(me, leader, origin, melee_role)
    if melee_role or encounter.phase ~= "combat" or not leader or not origin then return false end
    if unit(leader, "get_guid") == unit(me, "get_guid") then return false end
    local pos = unit(leader, "get_position")
    if not pos then return false end
    return distance(origin, pos) > encounter.COMBAT_LEASH_YD ^ 2
end
--- 0.67.0: a ranged / healer character in a fight is past the combat leash (+ LEASH_SLACK_YD) from the tank
function encounter.combat_leash(me, leader, origin, target, melee)
    if encounter.phase ~= "combat" or not target or not leader or melee then return false end
    if unit(leader, "get_guid") == unit(me, "get_guid") then return false end
    local lead_pos = unit(leader, "get_position")
    local leash = encounter.COMBAT_LEASH_YD
    return lead_pos ~= nil and distance(origin, lead_pos) > (leash + encounter.LEASH_SLACK_YD) ^ 2   -- 0.59.0: + slack
end
--- 0.67.0 (audit N9): a spot within the combat leash (+ slack) of the tank - the line-of-sight walk's spot must be
--- one, or the leash walked us back out of sight and the two took turns
function encounter.leashed_spot(leader, x, y, z)
    local there = unit(leader, "get_position")
    if not there then return true end
    return distance({ x = x, y = y, z = z }, there) <= (encounter.COMBAT_LEASH_YD + encounter.LEASH_SLACK_YD) ^ 2
end
-- 0.84.0 (follow audit Phase 2, M10): the game shows units only within view range, so a tank reported farther than
-- FOLLOW_FAR_YD is on another map (log 2026-12-12 20:19-20:21: tank_yd 1900+, a follow walk sent toward it)
encounter.FOLLOW_FAR_YD = 500
--- 0.84.0 (follow audit Phase 2, M1): yards the tank covers in field.LEAD_S while it walks (0 standing, in the air or
--- unreadable). game_object:is_moving / get_movement_speed (live stub game_object.lua).
--- 0.88.0 (user 2026-12-14: "Spell casting is not casting correctly Mage class"; log 15:13-15:19): never in a fight. The
--- tank keeps moving while it fights, so the lead (walk from `hold` yd, never "near") restarted a follow walk the
--- fight's stop had just ended, every few ticks: act=follow in 10% of combat snapshots (0.84.0: 1%) with the tank 9-15 yd
--- away and the target 16-30 yd, walking instead of casting.
function encounter.tank_lead(leader)
    if encounter.phase == "combat" then return 0 end
    if not leader or unit(leader, "is_moving") ~= true or field.airborne(leader) == true then return 0 end
    return field.lead_yd(unit(leader, "get_movement_speed"))
end
-- 0.87.0 (follow audit Phase 4, M6): close in a straight line but far to walk (a wall, a hairpin, a balcony):
-- AXIOM's walking distance (nav.route_gap, find_distance) over `near_yd` + WALLED_EXTRA_YD is not "near"
encounter.WALLED_EXTRA_YD = 10
function encounter.walled(origin, there, near_yd)
    if not origin or not there then return false end
    local walk = nav.route_gap(origin, there)
    return type(walk) == "number" and walk > near_yd + encounter.WALLED_EXTRA_YD
end
function encounter.catch_up(leader, origin, minimum, maximum, safe_point, now, key, me)
    local hold = encounter.follow_hold(minimum, maximum)
    local there = leader and unit(leader, "get_position")
    if there and origin and distance(origin, there) > encounter.FOLLOW_FAR_YD ^ 2 then      -- 0.84.0: M10
        note("tank_far", "The tank is on another map (beyond view range): not following it.")
        if nav.following() then nav.release() end
        return
    end
    -- 0.84.0 (M1): while the tank walks a walk starts once we are `hold` yd behind (not maximum + slack) and a
    -- walk under way is kept: the goal leads the tank (field.follow_point `lead`), re-aimed without a stop. The
    -- 0.78.0 2 yd slack (user: no small jitter steps) stays for a STANDING tank.
    local lead = encounter.tank_lead(leader)
    -- 0.11.0 (user: "allow more distance before starting a move, so movement is smoother and
    -- less choppy"): standing, a walk starts only FOLLOW_SLACK yd past the follow range
    -- 0.14.0: only on our floor - a leader on the floor above / below is never "close enough"
    -- and not across a hairpin's wall (field.near reads the trail)
    local start_yd = lead > 0 and hold or maximum + encounter.FOLLOW_SLACK
    local walled = encounter.walled(origin, there, start_yd)                  -- 0.87.0: M6
    if leader and not nav.following() and field.near(leader, origin, start_yd, now) and not walled then
        nav.release()
        return
    end
    -- out of combat: spread out (I7) and keep the tank between us and the next pack (I6)
    local calm = encounter.phase ~= "combat"
    -- 0.61.0: AXIOM ends a walk within nav.ARRIVE_YD (5 yd) of its goal; aimed at the band itself the walk
    -- "arrived" 5 yd short, stood until the tank was `maximum` away again, and fell behind a walking tank
    local point, why, route, landing_at = field.follow_point(leader, origin, math.max(2, minimum - nav.ARRIVE_YD), maximum,
        safe_point, now, encounter.spread, calm and encounter.danger or nil, hold, lead, walled)
    -- 0.14.0: the leader is in the air (a jump or a drop) - a walk of ours goes on, none starts
    if not point and why == "wait" then return end
    -- a goal well below us while drops are off (health / combat, nav.drop_limit): AXIOM walks
    -- round when a way exists, else answers unreachable; say so once
    if point and point.z < origin.z - field.FLOOR_DZ and nav.drop_limit() == false then
        note("drop_off", "The leader is below us and drops are off at this health / in combat: walking round if there is a way.")
    end
    local last = not leader and encounter.last_tank
    if not point and last and now - last.seen_at <= 12 and distance(origin, last.point) > 4^2
        and safe_point(last.point.x, last.point.y, last.point.z) then
        point = last.point
    end
    if not point then nav.release() return end
    -- one walk re-aimed as the leader moves (nav.follow), never stop-start
    nav.follow(origin, point, safe_point, now, function()
        local player_pos = unit(me, "get_position")
        if not player_pos then return false end
        if last then
            return encounter.last_tank == last and core.time() - last.seen_at <= 12 and distance(player_pos, last.point) > 4^2
        end
        return unit(leader, "get_position") ~= nil
    end, nil, route, landing_at)                                              -- 0.85.0: M3 / M4
end

-- 0.63.0 (user: "intelligent casting logic to choose the spell order for single, multi-target and Racials
-- handled automatically"): the order is always the shared engine's, from the Spells tab's ticked spells
function encounter.preferred()
    return false
end

-- 0.79.0 (user 2026-12-13): the Polestar Party Mage rotation (mage_rotation.lua). One context per tick; the spells it
-- wants go out through the rotation's own cast path (cast(): eligibility, pull / immunity / sight / facing gates, the
-- walk handoff), a damage spell at the rank mage_ranks picks (lower ranks at or below 25 % mana).
function encounter.mage_ctx(me, target, pack, now)
    local memo = encounter.mage_ctx_memo
    if memo and memo.now == now and memo.me == me and memo.target == target then return memo.c end
    if current_class ~= 8 then encounter.mage_ctx_memo = nil return nil end
    local c = encounter.mage_rotation.context({ me = me, target = target, pack = pack or {}, izi = izi,
        enums = require("common/enums"), now_ms = safe(core.game_time), fleeing = encounter.fleeing,
        controlled = encounter.controlled,
        ticked = function(name) return not opt.spells_tab.off(name) end })
    encounter.mage_ctx_memo = { now = now, me = me, target = target, c = c }
    return c
end
--- the units of threat rows ({ unit = ... })
function encounter.rows_units(rows)
    local out = {}
    for _, row in ipairs(rows or {}) do if type(row) == "table" and row.unit then out[#out + 1] = row.unit end end
    return out
end
function encounter.mage_priority(me, target, pack, now)
    local c = encounter.mage_ctx(me, target, pack, now)
    if not c or not target then return nil end
    local MR = encounter.mage_rotation
    for _, name in ipairs(MR.wanted(c)) do
        local ids = c.learned(name)
        if type(ids) == "table" and #ids > 0 then
            local id = MR.RANKED[name] and encounter.ranks.enabled and encounter.rank_choice(ids, 1, name) or ids[#ids]
            local result = cast({ id }, MR.SELF[name] and me or target, me, now)
            if result then
                if result == "cast" then encounter.log_event("mage.priority", { spell = name, id = id }) end
                return result
            end
        end
    end
    return nil
end
--- 0.79.0: during our own cast / channel - Ice Lance at the tail of a Frostbolt on a shatter target, or over an Arcane
--- Missiles channel once Fingers of Frost is up (sent over the cast: spell_cast.over_cast)
function encounter.mage_tail(me, target, pack, now)
    local c = encounter.mage_ctx(me, target, pack, now)
    if not c then return nil end
    local MR = encounter.mage_rotation
    local cast_id = unit(me, "get_active_cast_or_channel_id")
    local frostbolt, missiles = false, false
    for _, id in ipairs(MR.FAMILIES["Frostbolt"]) do frostbolt = frostbolt or id == cast_id end
    for _, id in ipairs(MR.FAMILIES["Arcane Missiles"]) do missiles = missiles or id == cast_id end
    local why = MR.tail(c, { cast_id = cast_id, rem_ms = unit(me, "get_channeling_or_casting_remaining_ms"),
        frostbolt = frostbolt, missiles = missiles })
    if not why then return nil end
    local ids = c.learned("Ice Lance")
    local id = type(ids) == "table" and ids[#ids]
    local spell = id and safe(izi.spell, id)
    local sent = spell and opt.casting.over_cast(spell, id, target, "Ice Lance (shatter)") == true
    encounter.log_event("mage.shatter", { reason = why, id = id, sent = sent == true })
    return sent and (why == "tail" and "Ice Lance at the end of Frostbolt" or "Ice Lance over Arcane Missiles") or nil
end

function encounter.auto_rotate(me, target, origin, now, melee, pack, attackers)
    if melee and encounter.in_melee(me, target, origin) then
        if not nav.release() then return true end
        melee_attack(me, target, now)
    end
    -- 0.79.0: the Polestar Party Mage priority first; the engine skips the spells it owns (quest_rotation.set_mage_hold)
    if current_class == 8 then
        local mc = encounter.mage_ctx(me, target, pack, now)
        safe(encounter.rotation.set_mage_hold, mc and function(name) return encounter.mage_rotation.engine_holds(mc, name) end or nil)
        if mc and not melee and encounter.mage_priority(me, target, pack, now) then return true end
    else
        safe(encounter.rotation.set_mage_hold, nil)
    end
    local acted, err = encounter.rotation.tick(me, target, pack, false, attackers, true)
    if err then note("rotation", "Shared Zygor rotation could not load: " .. err) end
    -- 0.76.0: the engine cast nothing - out of range of all its ticked attack spells? then the positioning walks in
    if not acted and not melee and target then
        opt.range_short(me, target, encounter.rotation.attack_ids(me, now), now)
    end
    return acted
end

-- 0.10.6 (user: "manage mana use; smaller mob packs and non-boss enemies: only the Windfury
-- totem"). A big fight is a boss or BIG_PACK or more enemies fighting; it stays big until the
-- fight ends, so the plan does not change as its enemies die.
encounter.BIG_PACK = 4
function encounter.is_boss(enemy)
    return unit(enemy, "is_boss") == true or unit(enemy, "get_classification") == 3
end
function encounter.assess_fight(pack, target)
    if encounter.big_fight then return end
    local boss = encounter.is_boss
    local big = #(pack or {}) >= encounter.BIG_PACK or boss(target)
    for _, enemy in ipairs(pack or {}) do big = big or boss(enemy) end
    encounter.big_fight = big
end

-- 0.10.12 (user: "Magma Totem not being cast in combat"; chose "2+ enemies close"): a small
-- fight also gets Magma (highest rank) once MAGMA_PACK or more fighting enemies stand within
-- MAGMA_YD of us. Forever's Fire Nova needs that Fire totem standing too.
encounter.MAGMA_PACK, encounter.MAGMA_YD = 2, 8
function encounter.close_fighters(origin)
    local n = 0
    for _, enemy in ipairs(safe(izi.enemies, encounter.MAGMA_YD + 2) or {}) do
        local at = alive(enemy) and unit(enemy, "is_in_combat") == true
            and not encounter.controlled(enemy) and unit(enemy, "get_position")
        if at and distance(origin, at) <= encounter.MAGMA_YD ^ 2 then n = n + 1 end
    end
    return n
end

--- The fight's totems: the saved order in a big fight, else Windfury (highest rank), and
--- Magma with enemies packed close.
-- 0.10.14 (user: "Shaman Enhancement: use Strength of Earth, Windfury and Mana Spring totems
-- during all combat; if there are 3 or more enemy targets or the enemy target is a boss then
-- also use the Searing Totem"). Highest learned rank of each; fighting enemies are counted
-- within ENH_PACK_YD. This replaces the saved order and the small-fight rules for Enhancement.
encounter.ENH_SEARING_PACK, encounter.ENH_PACK_YD = 3, 30
function encounter.enhancement_totems(origin, target)
    local learned = function(id) return selected_spells[id] ~= nil end
    local list = {}
    for _, base in ipairs({ 8512, 8075, 5675 }) do        -- Windfury, Strength of Earth, Mana Spring
        list[#list + 1] = profiles.highest_shaman_rank(base, learned)
    end
    local searing = profiles.highest_shaman_rank(3599, learned)
    if not searing then return list end
    local boss, fighting = target ~= nil and encounter.is_boss(target), 0
    for _, enemy in ipairs(safe(izi.enemies, encounter.ENH_PACK_YD) or {}) do
        local at = alive(enemy) and unit(enemy, "is_in_combat") == true
            and not encounter.controlled(enemy) and unit(enemy, "get_position")
        if at and distance(origin, at) <= encounter.ENH_PACK_YD ^ 2 then
            fighting = fighting + 1
            boss = boss or encounter.is_boss(enemy)
        end
    end
    if boss or fighting >= encounter.ENH_SEARING_PACK then list[#list + 1] = searing end
    return list
end

function encounter.totem_list(origin, target)
    if current_spec == 263 and origin then return encounter.enhancement_totems(origin, target) end
    if encounter.big_fight then return rotation(current_key, "totems", defaults) end
    local learned = function(id) return selected_spells[id] ~= nil end
    local list = { profiles.highest_shaman_rank(8512, learned) }
    local magma = profiles.highest_shaman_rank(8190, learned)
    if magma and origin and encounter.close_fighters(origin) >= encounter.MAGMA_PACK then
        list[#list + 1] = magma
    end
    return list
end

-- Mana % under which a melee stops using damage spells and abilities and only swings:
-- the rest of the mana is for heals, the shield and finishing a runner.
encounter.MANA_SMALL, encounter.MANA_BIG = 50, 20
function encounter.save_mana(me, role)
    if role ~= "melee" and role ~= "hybrid" then return false end
    local max, current = unit(me, "get_max_power", 0), unit(me, "get_power", 0)
    if not max or max <= 0 or not current then return false end
    local floor = encounter.big_fight and encounter.MANA_BIG or encounter.MANA_SMALL
    return current * 100 < floor * max
end

-- yards around the drop within which a fire totem can hit (0: it does not attack)
encounter.FIRE_REACH = { ["Magma Totem"] = 10, ["Fire Nova Totem"] = 12, ["Searing Totem"] = 22,
    ["Flametongue Totem"] = 0, ["Frost Resistance Totem"] = 0, ["Totem of Wrath"] = 0 }

-- opening: behind the tank at a fight's start (encounter.opening) - no melee reach needed
function encounter.cast_totems(me, leader, target, origin, now, opening)
    if current_class ~= 7 or encounter.phase ~= "combat" or nav.chasing()
        or not encounter.within_party_range(leader, origin) then return false end
    -- A party combat flag alone is not an opener. Get to the enemy before
    -- spending GCDs on the saved order, especially for Enhancement.
    if not alive(target) or unit(me, "can_attack", target) ~= true
        or unit(target, "is_in_combat") ~= true or encounter.controlled(target)
        or decisions.blocked(target) then return false end
    local role = profiles.select(current_class, current_spec)
    -- 0.10.8: the game's melee range is close enough; waiting for 4 yd left fights with no
    -- totem when the character settled a little farther out
    if not opening and (role == "melee" or role == "hybrid") and not encounter.can_swing(me, target, origin) then
        return false
    end
    local ally = unit(leader, "get_position")
    if ally and distance(origin, ally) > 30^2 then return false end
    local enemy = unit(target, "get_position")
    if not enemy or distance(origin, enemy) > 30^2 then return false end
    return totem_order.tick(deployed_totems, encounter.totem_list(origin, target),
        selected_spells, origin, now, {
            info = function(slot) return safe(core.spell_book.get_totem_info, slot) end,
            -- 0.70.0 (API audit): izi gcd_remains (live stub izi_sdk.lua 272), the seconds LEFT; core.spell_book.
            -- get_global_cooldown is declared as the GCD's duration (core.lua 5594), always > 0 when read as "left"
            gcd = function() return unit(me, "gcd_remains") or 0 end,
            cast = function(id)
                -- Offensive totems must not splash controlled or unengaged enemies.
                local row = selected_spells[id]
                if row.slot == 1 then
                    if not target or encounter.controlled(target) or decisions.blocked(target) then return end
                    -- Magma burns only what stands within 8 yd of it: wait until we are on the target
                    if profiles.shaman_family(id) == 8190 and (not enemy or distance(origin, enemy) > 8^2) then return end
                    -- 0.10.8: only as far as this totem reaches (any idle enemy within
                    -- 30 yd blocked it, which in a dungeon is nearly always)
                    local reach = encounter.FIRE_REACH[row.name or ""] or 30
                    for _, enemy in ipairs(safe(izi.enemies, 30) or {}) do
                        if alive(enemy) and (unit(enemy,"is_in_combat") ~= true or encounter.controlled(enemy)) then
                            local at = unit(enemy, "get_position")
                            if reach > 0 and (not at or distance(origin, at) <= reach * reach) then return end
                        end
                    end
                end
                return cast({id}, me, me, now)
            end,
        })
end

-- 0.11.0 (user: "when the tank enters combat stay behind the tank's position and place totems,
-- allowing the tank to get aggro before starting the attack rotation"). Shaman, at a fight's
-- start (begin_phase sets encounter.opener): walk to OPENER_BEHIND yd behind the tank (its far
-- side from the enemy), drop the fight's totems there, and hold the attack until the enemy has
-- been on the tank OPENER_AGGRO s. Ends at once when an enemy is on us, the target flees or
-- is not the tank's, or after OPENER_MAX s. The walk starts only OPENER_SLACK yd off the spot
-- and stops within OPENER_ARRIVE yd (no stop-start as the tank shuffles).
encounter.OPENER_BEHIND, encounter.OPENER_SLACK, encounter.OPENER_ARRIVE = 5, 3, 1.5
-- 0.17.0 (user: "begin attacking the enemy target sooner"): was 1.5 s of aggro, 8 s at most
encounter.OPENER_AGGRO, encounter.OPENER_MAX = 0.5, 4
function encounter.opening(me, tank, target, origin, safe_point, now, attackers)
    local o = encounter.opener
    if not o or o.done then return nil end
    local tank_id, me_id = unit(tank, "get_guid"), unit(me, "get_guid")
    local victim = unit(unit(target, "get_target"), "get_guid")
    if current_class ~= 7 or encounter.phase ~= "combat" or now - o.started >= encounter.OPENER_MAX
        or not target or not tank_id or tank_id == me_id or (attackers or 0) > 0 or victim == me_id
        or encounter.fleeing(target) or not encounter.tank_engaged(tank, target) then
        o.done = true
        if o.walking and nav.chasing() then nav.release() end
        return nil
    end
    if victim == tank_id then o.aggro_since = o.aggro_since or now else o.aggro_since = nil end
    local tank_name = unit(tank, "get_name") or "the tank"
    local spot = decisions.behind_tank(unit(tank, "get_position"), unit(target, "get_position"),
        encounter.OPENER_BEHIND)
    if o.walking and not nav.chasing() then o.walking = nil end         -- that walk has ended
    if spot and safe_point(spot.x, spot.y, spot.z) then
        local yards = o.walking and encounter.OPENER_ARRIVE or encounter.OPENER_SLACK
        if distance(origin, spot) > yards * yards then
            local guid = unit(target, "get_guid")
            if nav.chasing() and chase_guid ~= guid and not nav.release() then return "Moving behind " .. tank_name end
            chase_guid, opt.behind_walk = guid, nil
            if nav.follow(origin, spot, safe_point, now, function()
                return alive(target) and alive(tank) and unit(target, "get_guid") == guid
            end, true) then
                o.walking = true
                return "Moving behind " .. tank_name
            end
        elseif o.walking then
            if not nav.release() then return "Moving behind " .. tank_name end
            o.walking = nil
        end
    end
    if nav.owns_movement() or nav.movement_pending() then return "Moving behind " .. tank_name end
    if encounter.cast_totems(me, tank, target, origin, now, true) then
        encounter.face_for_totems(me, target)
        return "Placing totems behind " .. tank_name
    end
    if o.aggro_since and now - o.aggro_since >= encounter.OPENER_AGGRO then
        o.done = true
        return nil
    end
    return "Waiting for " .. tank_name .. " to take aggro"
end

-- 0.16.0 (user: "when pathing to the enemy target, as soon as navigation stops face the target
-- while totems are being cast"). The totem order holds the update (a GCD, then up to 1.5 s for
-- the client to confirm each totem: totem_order.lua), and facing came only after it. Totems
-- are self-cast instants, so turning does not disturb them. Only once no walk of ours or anyone
-- else's runs (AGENTS.md 5: never turn during a walk); encounter.face releases nothing then.
function encounter.face_for_totems(me, target)
    if not target or unit(me, "can_attack", target) ~= true then return false end
    if nav.owns_movement() or nav.movement_pending() or nav.chasing() then return false end
    return encounter.face(me, target, 40) == true
end

--- 0.7.1 (user: "use Earthbind Totem when enemy targets get low on health or begin to
--- flee"). A reaction, not part of the once-per-fight opener: dropped when our target
--- (within its 10 yd) is fleeing or at 30% health or less. Not for a mob about to die, not
--- while one of ours already stands, never next to a controlled or unpulled enemy.
local EARTHBIND, EARTHBIND_YD, EARTHBIND_HP, EARTHBIND_DYING = 2484, 10, 0.30, 0.08
-- Ranged damage at a target out of melee. Shaman: Frost Shock (slows it), Flame Shock, Earth
-- Shock, then Lightning Bolt; other classes: the ranged spell list. moving: a walk of ours
-- is under way - only spells cast on the move, the walk is not stopped.
function encounter.ranged_attack(me, target, now, moving)
    if current_class ~= 7 then
        local result = cast(rotation(current_key, "rangedsingle", defaults), target, me, now, nil, moving)
        if moving then return result == "cast" end
        return result ~= nil
    end
    local function learned(id)
        local spell = safe(izi.spell, id)
        return spell ~= nil and safe(spell.is_learned, spell) == true
    end
    -- 0.17.0 (user: "cast Frost Shock if off GCD, then Lightning Bolt"): a runner gets only
    -- Frost Shock (it slows), then the bolt
    local shocks = {}
    for _, base in ipairs(encounter.fleeing(target) and { 8056 } or { 8056, 8050, 8042 }) do
        shocks[#shocks + 1] = profiles.highest_shaman_rank(base, learned)
    end
    if cast(shocks, target, me, now, nil, true) == "cast" then return true end
    if moving then return false end
    local bolt = profiles.highest_shaman_rank(403, learned)
    -- nil when it cannot be cast (range, mana): movement is not stopped for it
    return bolt ~= nil and cast({ bolt }, target, me, now) ~= nil
end

-- 0.17.0 (user: "when enemy targets flee instantly begin casting ranged spells, if the class
-- has ranged spells"): every class, in melee range too (0.10.3: Shaman only, out of melee).
-- A class without a ranged list casts nothing here and chases as before.
function encounter.runner_cast(me, target, origin, now)
    if not encounter.fleeing(target) or unit(me, "can_attack", target) ~= true
        or unit(target, "is_in_combat") ~= true or encounter.controlled(target) or decisions.blocked(target) then
        return false
    end
    local pos = unit(target, "get_position")
    if not pos or distance(origin, pos) > 40 * 40 then return false end     -- the spell's own range decides
    return encounter.ranged_attack(me, target, now, false)
end

--- Is the target walking or running away from where we stand? Sampled every 0.25 s from its
--- own movement, so our walking toward it does not change the answer.
function encounter.retreating(target, origin, now)
    local guid, pos = unit(target, "get_guid"), unit(target, "get_position")
    if not guid or not pos then return false end
    local last = encounter.retreat
    if not last or last.guid ~= guid then
        encounter.retreat = { guid = guid, x = pos.x, y = pos.y, t = now, away = false }
        return false
    end
    if now - last.t >= 0.25 then
        local dx, dy = pos.x - last.x, pos.y - last.y
        last.away = dx * dx + dy * dy >= 0.16 and dx * (pos.x - origin.x) + dy * (pos.y - origin.y) > 0
        last.x, last.y, last.t = pos.x, pos.y, now
    end
    return last.away
end

-- 0.10.5 (user: "moving rapidly forward toward an enemy that flees or walks away; cast or use
-- a ranged attack to finish it; out of mana, wait until it is >= 10 yd, then move to it in
-- one move"). Chasing a retreating enemy step by step started and stopped a walk each time it
-- crossed melee range. Now: in melee range - stand and hit; farther - ranged spells; nothing
-- castable - wait until 10 yd, then one re-aimed walk until in melee. Returns what we are
-- doing, or nil when the normal approach applies.
encounter.PURSUE_YD = 10
function encounter.pursue(me, leader, target, origin, safe_point, now, can_cast)
    local guid = unit(target, "get_guid")
    local walking = guid ~= nil and opt.pursuit == guid and nav.chasing() == true
    if not walking then opt.pursuit = nil end
    local away = encounter.retreating(target, origin, now)
    if not (away or walking) or unit(target, "is_in_combat") ~= true then return nil end
    local pos = unit(target, "get_position")
    if not pos then return nil end
    local d2 = distance(origin, pos)
    local ally = unit(leader, "get_position")
    -- stay with the party: only a fleeing target is followed far from the tank
    if ally and not encounter.fleeing(target) and distance(origin, ally) > 45 * 45 then return nil end
    local function valid() return alive(target) and unit(target, "get_guid") == guid end
    if walking then
        if encounter.in_melee(me, target, origin) then
            nav.release()
            opt.pursuit = nil
            return nil
        end
        if can_cast then encounter.ranged_attack(me, target, now, true) end
        nav.follow(origin, pos, safe_point, now, valid, true)
        return "Moving to "
    end
    if encounter.can_swing(me, target, origin) then
        nav.end_chase()
        if can_cast and not encounter.save_mana(me, "melee") then
            if encounter.preferred() then
                cast(rotation(current_key, "meleesingle", defaults, dps_rotation), target, me, now)
            else
                encounter.auto_rotate(me, target, origin, now, true, { target }, 0)
            end
        end
        return "Attacking "
    end
    if d2 > 45 * 45 then return nil end
    if can_cast and d2 <= 30 * 30 and encounter.ranged_attack(me, target, now, false) then
        return "Casting at "
    end
    if d2 >= encounter.PURSUE_YD ^ 2 and nav.follow(origin, pos, safe_point, now, valid, true) then
        opt.pursuit = guid
        return "Moving to "
    end
    nav.end_chase()
    return "Waiting for "
end

function encounter.earthbind(me, target, origin, now)
    if current_class ~= 7 or encounter.phase ~= "combat" or not target
        or not encounter.big_fight                      -- 0.10.6: small fights are Windfury only
        or now < (encounter.earthbind_at or 0) or unit(me, "can_attack", target) ~= true
        or encounter.controlled(target) then return false end
    local health = hp(target)
    local fleeing = encounter.fleeing(target)
    if not fleeing and (health > EARTHBIND_HP or health <= EARTHBIND_DYING) then return false end
    local pos = unit(target, "get_position")
    if not pos or distance(origin, pos) > EARTHBIND_YD ^ 2 then return false end
    if (unit(me, "gcd_remains") or 0) > 0 then return false end      -- 0.70.0: time left, not the duration
    local info = safe(core.spell_book.get_totem_info, 2)
    if type(info) == "table" and info.have_totem == true
        and totem_order.same_totem(info.totem_name, safe(core.spell_book.get_spell_name, EARTHBIND) or "Earthbind Totem") then
        return false
    end
    for _, enemy in ipairs(safe(izi.enemies, EARTHBIND_YD) or {}) do
        if alive(enemy) and (unit(enemy, "is_in_combat") ~= true or encounter.controlled(enemy)) then return false end
    end
    if cast({ EARTHBIND }, me, me, now) ~= "cast" then return false end
    encounter.earthbind_at = now + 15                       -- its cooldown
    note("earthbind", fleeing and "Earthbind: the target is fleeing." or "Earthbind: the target is low.")
    return true
end

function encounter.assist(me, leader, now, members)
    -- A target that fled is killed before the tank's next one.
    local runner = encounter.runner
    if runner then
        if alive(runner.unit) and unit(runner.unit, "get_guid") == runner.guid
            and unit(me, "can_attack", runner.unit) == true
            and decisions.keep_runner(runner, unit(me, "get_position"), unit(runner.unit, "get_position"), now) then
            encounter.pull_target = runner.unit
            return runner.unit
        end
        encounter.runner, encounter.flee_sample = nil, nil
    end
    local leader_guid = unit(leader, "get_guid")
    if leader_guid ~= encounter.pull_leader or unit(leader, "is_in_combat") ~= true then
        encounter.pull_target = nil
    end
    encounter.pull_leader = leader_guid
    if unit(leader, "is_in_combat") ~= true then return end
    -- The tank's current target is attacked whoever it is hitting (a hunter
    -- pet, a player outside the party), and the tank's last target is kept
    -- while it fights on (the tank deselected it, or tab-targeted the next
    -- pack). Never a mob that is not in combat yet: that would pull it.
    local function engaged(target)
        if not alive(target) or unit(me, "can_attack", target) ~= true then return end
        local guid = unit(target, "get_guid")
        -- (a fleeing target is kept by encounter.runner above)
        if guid and unit(target, "is_in_combat") == true then return target end
    end
    local previous = encounter.pull_target
    -- the fight in progress first: does it run away from the tank?
    local tank_pos, prev_pos = unit(leader, "get_position"), unit(previous, "get_position")
    if previous and alive(previous) and tank_pos and prev_pos then
        local fleeing
        encounter.flee_sample, fleeing = decisions.flee_step(encounter.flee_sample, unit(previous, "get_guid"),
            hp(previous), unit(previous, "is_moving") == true, math.sqrt(distance(tank_pos, prev_pos)), now)
        if fleeing and unit(me, "can_attack", previous) == true then
            encounter.runner = { unit = previous, guid = unit(previous, "get_guid"), since = now }
            note("flee", "Target is fleeing - chasing it down before the next one.")
            return previous
        end
    end
    encounter.pull_target = engaged(unit(leader, "get_target")) or engaged(previous)
    return encounter.pull_target
end

-- 0.10.4 (user: "when combat starts attack the enemy with the lowest health, and continue
-- until dead"). Chosen from the enemies already in the tank's fight (and, with "Fight back",
-- those hitting us) - never an unpulled one. The choice is kept until it dies; it is dropped
-- only when it cannot be attacked (out of combat, crowd-controlled, immune, over 45 yd).
-- Equal health: the tank's target.
encounter.MARK_SKULL, encounter.MARK_CROSS = 8, 7
--- 0.67.0: the valid party-fight enemy carrying the skull, else the cross; nil when none is marked
function encounter.marked_target(me, tank, assisted, threats, valid, self_fighting)
    local me_id = unit(me, "get_guid")
    local found = {}
    local function look(enemy)
        local mark = unit(enemy, "get_target_marker_index")
        if (mark == encounter.MARK_SKULL or mark == encounter.MARK_CROSS) and not found[mark] and valid(enemy) then
            found[mark] = enemy
        end
    end
    if assisted then look(assisted) end
    for _, row in ipairs(threats or {}) do
        if encounter.tank_engaged(tank, row.unit) or (self_fighting and row.victim == me_id) then look(row.unit) end
    end
    return found[encounter.MARK_SKULL] or found[encounter.MARK_CROSS]
end
function encounter.focus_target(me, tank, assisted, threats, origin, self_fighting)
    local function valid(enemy)
        if not enemy or not alive(enemy) or unit(me, "can_attack", enemy) ~= true
            or unit(enemy, "is_in_combat") ~= true or encounter.controlled(enemy)
            or decisions.blocked(enemy) then return false end
        local pos = unit(enemy, "get_position")
        return pos ~= nil and distance(origin, pos) <= 45 * 45
    end
    -- audit 2026-12-05, item 5: the choice is kept until it dies WHILE it is still the party's
    -- fight. Dropped early only on positive evidence: its current victim is known, is not the tank,
    -- a party member or us, and the tank holds no threat on it (it chased someone else away).
    local me_id = unit(me, "get_guid")
    local function left_fight(enemy)
        if encounter.tank_engaged(tank, enemy) then return false end
        local victim = unit(unit(enemy, "get_target"), "get_guid")
        if victim == nil then return false end
        return victim ~= me_id and (encounter.member_ids or {})[victim] == nil
    end
    -- 0.67.0 (audit T5): the party's kill order - a skull (raid icon 8), else a cross (7) on an enemy we may attack
    -- (game_object:get_target_marker_index, live stub game_object.lua 181) wins over the kept focus and the lowest health
    local marked = encounter.marked_target(me, tank, assisted, threats, valid, self_fighting)
    if marked then
        encounter.focus_unit, encounter.focus_guid = marked, unit(marked, "get_guid")
        return marked
    end
    local allowed = {}
    if valid(assisted) then allowed[#allowed + 1] = assisted end
    for _, row in ipairs(threats or {}) do
        if (encounter.tank_engaged(tank, row.unit) or (self_fighting and row.victim == me_id)) and valid(row.unit) then
            allowed[#allowed + 1] = row.unit
        end
    end
    -- 0.78.0 (user 2026-12-12: "If lowest health target is out of range then attack another target"): the enemies
    -- the tank holds that we can reach from here; while one is in reach, an out-of-reach one is not chosen (or kept)
    local reachable = encounter.in_reach and encounter.in_reach(me, origin, allowed) or {}
    if valid(encounter.focus_unit) and unit(encounter.focus_unit, "get_guid") == encounter.focus_guid then
        local out_of_reach = #reachable > 0 and not encounter.reaches(me, origin, encounter.focus_unit)
        -- 0.48.0: Casting tab "Switch when the focus leaves the fight" off = keep it until it dies
        if not out_of_reach and (opt.tune_focus_switch:get_state() ~= true or not left_fight(encounter.focus_unit)) then
            return encounter.focus_unit
        end
        note("focus", out_of_reach and "Focus target out of range - attacking one in range."
            or "Focus target left the party's fight - picking the next one.")
    end
    if #reachable > 0 then allowed = reachable end
    -- 0.70.0 (user: "checking player position for target LoS"): a ranged character's NEW focus is one its spells
    -- can see (cast_view.read: the game's spell line of sight, rate-limited); none in sight keeps them all
    if encounter.ranged_role() and encounter.cast_view then
        local clock = core.time()
        allowed = encounter.tactics.sighted(allowed, function(enemy)
            return encounter.cast_view.read(opt.view_guid(me, enemy), me, enemy, opt.VIEW_PROBE_ID, clock)
        end)
    end
    local best, lowest
    for _, enemy in ipairs(allowed) do
        -- 0.67.0 (audit T6): by health PERCENT (raw health put a fresh 1500-health caster before an elite at 40%)
        local health = hp(enemy) or math.huge
        if not lowest or health < lowest then best, lowest = enemy, health end
    end
    -- 0.22.0: the Target Selector's best-ranked enemy among those we may attack; none ranked
    -- (module missing, option off) keeps the lowest-health rule above
    if opt.smart_target:get_state() == true then
        best = safe(opt.smart.pick, allowed) or best
    end
    encounter.focus_unit, encounter.focus_guid = best, unit(best, "get_guid")
    return best
end

--- 0.78.0: can this character attack `enemy` from `origin` now? Ranged: within the attack range of the Spells-tab
--- spells (encounter.attack_reach, set every tick from decisions.spacing; 30 yd until known). Melee: within the
--- game's melee reach (get_melee_reach) + REACH_SLACK_YD.
encounter.REACH_SLACK_YD = 1.5
function encounter.reaches(me, origin, enemy)
    local pos = unit(enemy, "get_position")
    if not origin or not pos then return false end
    local reach
    if encounter.ranged_role() then
        reach = encounter.attack_reach or 30
    else
        reach = (unit(me, "get_melee_reach", enemy) or 5) + encounter.REACH_SLACK_YD
    end
    return distance(origin, pos) <= reach * reach
end
function encounter.in_reach(me, origin, list)
    local out = {}
    for _, enemy in ipairs(list or {}) do
        if encounter.reaches(me, origin, enemy) then out[#out + 1] = enemy end
    end
    return out
end

--- 0.70.0: this character plays a ranged or healer role (casts from range)
function encounter.ranged_role()
    local role = profiles.select(current_class, current_spec)
    return role == "ranged" or role == "healer"
end

function encounter.fleeing(target)
    local runner = encounter.runner
    return runner ~= nil and target ~= nil and unit(target, "get_guid") == runner.guid
end

function encounter.enhancement()
    return current_class == 7 and current_spec == 263
end

-- 0.10.7 (user: "Shaman Enhancement: only cast ranged spells on fleeing targets"): against
-- an enemy that is not fleeing, no Lightning Bolt or Chain Lightning, and nothing at all from
-- beyond melee range. Heals, totems and self casts are not ranged attacks.
encounter.NUKES = { ["Lightning Bolt"] = true, ["Chain Lightning"] = true }
function encounter.range_held(me, id, target)
    -- 0.10.18: an interrupt is not a ranged attack - casters stand out of melee reach
    if encounter.interrupting ~= nil and encounter.interrupting == id then return false end
    if not encounter.enhancement() or unit(me, "can_attack", target) ~= true
        or encounter.fleeing(target) then return false end
    if encounter.NUKES[safe(core.spell_book.get_spell_name, id) or ""] then return true end
    local origin = unit(me, "get_position")
    return origin == nil or not encounter.can_swing(me, target, origin)
end
opt.range_held = encounter.range_held              -- cast() asks through opt.pull_safe
opt.fleeing = encounter.fleeing                    -- opt.swing_allows

-- 0.9.8 (user: "Enhancement should be in melee distance of enemy targets"): the old 10 yd tie
-- to the tank kept it out of melee. It now goes to its target like any melee.
function encounter.within_party_range(leader, origin)
    return true
end

-- 0.11.0 (user: "after combat wait 0.75 seconds before starting rest logic; only start eating
-- or drinking if health or mana is below the set threshold in the UI; while rest logic runs do
-- not perform any other actions until health and mana are >= 90%; prevent wasting food and
-- water"). The Rest tab's lines START a rest; once started (rest_latched) it runs to REST_DONE
-- for both. A new fight ends it; it starts again only under a line.
--- Nothing to rest for: no rest started and both above their lines, or a started rest at
--- REST_DONE for health and mana.
function encounter.rest_ready(me)
    if not encounter.rest_latched then return not encounter.rest_below(me) end
    local health, mana = encounter.rest_levels(me)
    return health >= encounter.REST_DONE and (mana == nil or mana >= encounter.REST_DONE)
end
-- 0.50.0 (user 2026-12-06: "When resting resume following and attacking when mana/health is 80% or
-- greater"): a started rest ends at 80% health and mana (was 90%).
encounter.REST_DONE, encounter.REST_DELAY = 80, 0.75
encounter.REST_WALK_S = 20      -- 0.38.0: longest walk to the tank before a rest (then it rests where it stands)

--- 0.55.0: the player has this power type (its maximum is above 0), read at most every 2 s (the Combat tab).
function encounter.uses_power(index)
    local now = core.time()
    local cache = encounter.power_cache
    if not cache or now >= cache.until_at then
        cache = { until_at = now + 2, values = {} }
        encounter.power_cache = cache
    end
    if cache.values[index] == nil then
        local me = safe(izi.me)
        local max = me and unit(me, "get_max_power", index)
        cache.values[index] = type(max) == "number" and max > 0
    end
    return cache.values[index]
end

--- Health and mana in percent; mana nil for a character without it.
function encounter.rest_levels(me)
    local max, mana = unit(me, "get_max_power", 0), unit(me, "get_power", 0)
    return hp(me) * 100, (max and max > 0 and mana) and mana * 100 / max or nil
end

--- Under a Rest tab line: a rest may start.
function encounter.rest_below(me)
    local health, mana = encounter.rest_levels(me)
    return health < opt.eat:get() or (mana ~= nil and mana < opt.drink:get())
end

--- Start a rest under a line, REST_DELAY s after the last fight ended. "wait" while the
--- delay runs, true while a rest is on.
function encounter.rest_start(me, now)
    if encounter.rest_latched then return true end
    if not encounter.rest_below(me) then return false end
    if now < (encounter.rest_from or 0) then return "wait" end
    encounter.rest_latched = true
    return true
end

--- The engine's lines: a started rest eats / drinks what is under REST_DONE.
function encounter.rest_lines(me)
    local eat, drink = opt.eat:get(), opt.drink:get()
    if encounter.rest_latched then
        local health, mana = encounter.rest_levels(me)
        if health < encounter.REST_DONE then eat = encounter.REST_DONE end
        if mana ~= nil and mana < encounter.REST_DONE then drink = encounter.REST_DONE end
    end
    encounter.rotation.set_rest_lines(eat, drink)
end

-- 0.10.8 (user: "when eating or drinking wait until finished or mana/health is above the set
-- threshold"): true while food or drink is being consumed and a line is still not reached.
-- Nothing of ours (following, a heal, a resurrect, a loot walk) breaks it off.
function encounter.mid_meal(me)
    return opt.rest:get_state() == true and unit(me, "is_in_combat") == false
        and encounter.rotation.consuming(me) == true and not encounter.rest_ready(me)
end

-- 2026-12-02 (user: "when the Mage is eating / drinking do NOT stop until it has the set mana %"):
-- a Mage whose started rest is still under REST_DONE mana, out of combat, is not broken off by the
-- party walking away, a fight starting around it or a hurt ally; only its own combat ends it.
function encounter.mage_drinking(me)
    if current_class ~= 8 or encounter.rest_latched ~= true or opt.rest:get_state() ~= true
        or unit(me, "is_in_combat") ~= false then return false end
    local _, mana = encounter.rest_levels(me)
    return mana ~= nil and mana < encounter.REST_DONE
end

-- 0.51.0 (user 2026-12-06: "when party members are moving wait to run rest logic until movement has
-- stopped"): a party member within PARTY_MOVE_YD (alive, not us) that moves holds off the rest - no rest
-- starts and a started one does not sit down between items - until the party has stood still for
-- PARTY_STILL_S. Food or drink already being consumed (mid_meal) is not broken off. Meanwhile we follow.
-- 0.52.0 (user 2026-12-06: "rest routine not running"): only the tank we follow counts. With every party
-- member counted, someone was nearly always moving (other followers' loot and follow walks, a healer
-- repositioning), so the party was never still for PARTY_STILL_S and a rest never started.
encounter.PARTY_MOVE_YD, encounter.PARTY_STILL_S = 40, 1.0
function encounter.note_party_motion(me, leader, origin, now)
    if not leader or unit(leader, "get_guid") == unit(me, "get_guid") then return false end
    local pos = unit(leader, "is_dead_or_ghost") ~= true and unit(leader, "is_moving") == true
        and unit(leader, "get_position")
    if pos and origin and distance(origin, pos) <= encounter.PARTY_MOVE_YD ^ 2 then
        encounter.party_moved_at = now
        return true
    end
    return false
end
function encounter.party_moving(now)
    return encounter.party_moved_at ~= nil and now - encounter.party_moved_at < encounter.PARTY_STILL_S
end
--- The rest waits for the party to stop: true while it moves and nothing is being consumed.
function encounter.rest_deferred(me, now)
    return encounter.party_moving(now) and not encounter.mid_meal(me)
end

-- keep: left behind - the started rest goes on once we are back with the party
function encounter.stand_up(me, keep)
    encounter.rest_walk_from, encounter.rest_walking = nil, false
    if encounter.resting then encounter.rotation.recover(me, true) end
    encounter.resting = false
    if not keep then encounter.rest_latched = false end
end

--- 0.9.7 (user: "stay with the party"): the tank is too far to sit - 45 yd, or 30 yd while it
--- fights. After such a break we do not sit again for a few seconds (no stop-start).
function encounter.left_behind(me, leader, now)
    local here, there = unit(me, "get_position"), unit(leader, "get_position")
    local limit = unit(leader, "is_in_combat") == true and 30 or 45
    if here and there and distance(here, there) > limit * limit then
        encounter.rest_after = now + 6
        return true
    end
    return now < (encounter.rest_after or 0)
end

-- 0.7.0 (user: "rest should always run after looting, resume when mana >= 60%").
function encounter.recover(me, leader)
    if unit(me, "is_in_combat") ~= false or not opt.rest:get_state() then
        encounter.resting = encounter.rotation.recover(me, true)
        encounter.rest_latched = false
        return false
    end
    local now = core.time()
    if encounter.rest_ready(me) then
        encounter.stand_up(me)
        return false
    end
    if not encounter.mid_meal(me) and not encounter.mage_drinking(me) and encounter.left_behind(me, leader, now) then
        encounter.stand_up(me, true)
        return false
    end
    if encounter.rest_deferred(me, now) then                   -- 0.51.0: the party is moving
        encounter.stand_up(me, true)
        return false
    end
    -- 0.38.0 (user: "Move to tank x, y, z position before running rest routine to avoid falling behind party"):
    -- a rest that is about to start (or sits between two items) first closes the distance to the tank to the
    -- 10 - 15 yd window; after REST_WALK_S seconds without arriving it rests where it stands
    local context = encounter.rest_context
    if context and leader and unit(leader, "get_guid") ~= unit(me, "get_guid") and not encounter.mid_meal(me)
        and not encounter.mage_drinking(me) and (encounter.rest_latched or encounter.rest_below(me)) then
        local there = unit(leader, "get_position")
        if there and distance(context.origin, there) > decisions.FOLLOW_MAX_YD ^ 2 then
            encounter.rest_walk_from = encounter.rest_walk_from or now
            if now - encounter.rest_walk_from <= encounter.REST_WALK_S then
                encounter.rest_walking = true
                encounter.catch_up(leader, context.origin, decisions.FOLLOW_MIN_YD, decisions.FOLLOW_MAX_YD,
                    context.safe_point, now, context.key, me)
                return true
            end
        else
            encounter.rest_walk_from = nil
        end
    end
    encounter.rest_walking = false
    local started = encounter.rest_start(me, now)
    if started == "wait" then return true end           -- 0.11.0: REST_DELAY after the fight
    if not started then return false end
    encounter.rest_lines(me)
    local recovering, err = encounter.rotation.recover(me, false)
    encounter.resting = recovering == true
    if err then
        note("recovery", "Recovery unavailable: " .. err)
        return false
    end
    -- 0.9.7: under the set amounts we wait here even with nothing to eat or drink
    return true
end

function encounter.sync_target(me, target)
    local guid = unit(target, "get_guid")
    if nav.chasing() and chase_guid ~= guid then nav.end_chase() end
    if last_swing_target and last_swing_target ~= guid then
        safe(core.input.stop_attack)
        opt.casting.reset_wand()
        last_swing_target = nil
    end
    if guid and unit(unit(me, "get_target"), "get_guid") ~= guid then
        safe(core.input.set_target, target)
    end
end

-- every damage-breakable crowd control (profiles.breakable_control + tooltip check)
-- audit 2026-12-05, item 6: pvp_helper's CC database as a second opinion (cc_check.lua)
encounter.cc_check = require("cc_check")
encounter.cc_check.configure({ enabled = function() return opt.cc_helper:get_state() == true end })

-- 0.48.0: Casting tab tuning. cast_tuning.lua lowers the area-spell threat limit and lengthens the pull
-- delay for the session when an area spell pulls an enemy off the tank (sliders = the starting values).
encounter.tuning = require("cast_tuning").new()
--- The effective area threat limit % and pull delay (s) now.
function encounter.tune_values()
    local ok, tenths = pcall(encounter.rotation_options.value, "threat_delay")
    local base_delay = (ok and tonumber(tenths) or 10) / 10
    return encounter.tuning.effective(opt.tune_aoe_threat:get(), base_delay, opt.tune_learn:get_state() == true)
end
--- { [guid] = unit } of the enemies attacking the tank (the ones an area spell must not pull off it).
function encounter.tank_held(tank, enemies)
    local held, tank_id = {}, unit(tank, "get_guid")
    if tank_id == nil then return held end
    for _, enemy in ipairs(enemies or {}) do
        local g = unit(enemy, "get_guid")
        if g ~= nil and unit(unit(enemy, "get_target"), "get_guid") == tank_id then held[g] = enemy end
    end
    return held
end
function encounter.tune_summary()
    local ok, tenths = pcall(encounter.rotation_options.value, "threat_delay")
    return encounter.tuning.summary(opt.tune_aoe_threat:get(), (ok and tonumber(tenths) or 10) / 10,
        opt.tune_learn:get_state() == true)
end
function encounter.controlled(target)
    if target == nil then return false end
    return decisions.controlled(target, profiles.breakable_control)
        or encounter.cc_check.breakable(target, unit(target, "get_guid"))
end

function encounter.protect_control(me, target)
    if not encounter.controlled(target) and not decisions.blocked(target) then return false end
    local guid = unit(target, "get_guid")
    if guid and guid == unit(unit(me, "get_target"), "get_guid") then
        safe(core.input.stop_attack)
        opt.casting.reset_wand()
        last_swing_target = nil
    end
    if guid and guid == unit(unit(me,"get_active_spell_target"),"get_guid")
        and unit(me,"can_attack",target) == true then opt.cancel_spells("crowd-controlled target") end
    return true
end

function encounter.defend(me, now)
    if unit(me, "is_in_combat") ~= true then return end
    local health = hp(me) * 100
    local future = unit(me, "get_health_percentage_inc")     -- audit 12-05: incoming damage too
    for _, row in ipairs(defensive_spells) do
        if decisions.defend_due(health, future, row[2], opt.tune_forecast:get() / 100)
            and cast({row[1]}, me, me, now) then return true end
    end
end

function encounter.out_of_reach(origin, target, yards)
    local pos = target and unit(target, "get_position")
    return pos ~= nil and distance(origin, pos) > yards * yards
end

function encounter.in_melee(me, target, origin)
    local pos = unit(target, "get_position")
    local reach = opt.melee_reach(me, target)
    return pos and distance(origin, pos) < reach * reach
end

-- 0.10.2 (user: "face and attack enemy targets"): swings and melee abilities start at the
-- game's own melee range; the walk still goes on to opt.melee_reach (4 yd for Enhancement).
-- Waiting for 4 yd left a mob that a route could not close on unattacked.
function encounter.can_swing(me, target, origin)
    local pos = unit(target, "get_position")
    local reach = math.max(unit(me, "get_melee_reach", target) or 5, opt.melee_reach(me, target))
    return pos and distance(origin, pos) < reach * reach
end

function encounter.face(me, target, limit)
    if not target or not unit(me, "can_attack", target) then return end
    return encounter.face_position(me, unit(target, "get_position"), limit, unit(target, "get_guid"))
end

--- Turn towards a world point (same turn logic as face); true while a turn is being made.
function encounter.face_position(me, destination, limit, guid, wait_for_walk)
    local origin = unit(me, "get_position")
    guid = guid or "ground"
    limit = limit or 60
    local rotation = unit(me, "get_rotation")
    if not origin or not destination or type(rotation) ~= "number" or distance(origin, destination) > limit * limit then return end
    -- 0.59.0: a point within 2 yd (a ground spell under us) has no heading to turn to - it never "settled" and
    -- look_at went out every frame
    local dx, dy = destination.x - origin.x, destination.y - origin.y
    if dx * dx + dy * dy < 4 then opt.turning = nil return end
    local heading = math.atan2(destination.y - origin.y, destination.x - origin.x)
    local difference = math.abs((heading - rotation + math.pi) % (2 * math.pi) - math.pi)
    if difference <= math.rad(35) then opt.turning = nil return end
    if wait_for_walk and nav.movement_pending() then return true end
    -- 0.67.2 (API KB audit F1): release() is true for another driver's walk (not ours to stop) while AXIOM still
    -- moves us - never turn during an active walk (AGENTS.md 5): wait until nothing moves
    if not nav.release() or nav.movement_pending() then return true end
    local point = vec3.new(destination.x, destination.y, destination.z)
    -- 0.10.2: still not turned after 0.6 s of asking - face it with the core call
    local now = core.time()
    local turn = opt.turning
    if not turn or turn.guid ~= guid or now - turn.last > 0.5 then
        turn = { guid = guid, since = now }
        opt.turning = turn
    end
    turn.last = now
    -- 0.59.0: look_at / look_at_position at most every send_rate gap (0.3 / 0.15 s), not every frame
    if now - turn.since >= 0.6 then
        if not opt.rate or opt.rate.allow("look_at", now) then
            safe(movement_handler.unlock_look_at, movement_handler)
            safe(core.input.look_at, point)
        end
        return true
    end
    if not opt.rate or opt.rate.allow("turn", now) then safe(movement_handler.look_at_position, movement_handler, 0.35, 0, point) end
    return true
end

local corpse, next_corpse_scan, loot_map = nil, 0, nil
-- Re-read the actual cast recipient or ground point at handoff. A turn is a
-- separate frame: only the observed heading can authorize the submission.
opt.casting.set_facing(function(me, point, guid)
    if not point or not unit(me, "get_position") or type(unit(me, "get_rotation")) ~= "number" then return false end
    return not encounter.face_position(me, point, math.huge, guid, true)
end)
local skipped_corpses = {}
local next_imbue = 0
--- 0.9.8 (user: "Shaman should always keep Lightning Shield up"): recast whenever it is
--- gone (it falls off when its charges are used). Not while mounted, casting, or eating /
--- drinking (a cast would stand us up).
local LIGHTNING_SHIELD = { 10432, 10431, 8134, 945, 905, 325, 324 }   -- best rank first
function encounter.shield(me, now)
    if current_class ~= 7 or now < (encounter.shield_at or 0) or not alive(me)
        or unit(me, "is_mounted") == true or unit(me, "is_on_taxi") == true
        or unit(me, "is_casting_spell") == true or unit(me, "is_channelling_spell") == true
        or encounter.resting or encounter.rest_latched or encounter.rotation.consuming(me) == true then return false end
    for _, id in ipairs(LIGHTNING_SHIELD) do
        if unit(me, "buff_up", id) == true then return false end
    end
    for _, id in ipairs(LIGHTNING_SHIELD) do
        if known(id) then
            encounter.shield_at = now + 1.5                      -- one try per global cooldown
            return cast({ id }, me, me, now) == "cast"
        end
    end
    return false
end

-- 0.10.9 (user: "check enemy auras that can be purged; if the enemy is immune to spells,
-- pause spell casting until the aura has gone"). Caster classes only: a warrior's or rogue's
-- abilities are not spells, and Stormstrike is a weapon attack.
encounter.SPELL_CLASSES = { [2] = true, [5] = true, [7] = true, [8] = true, [9] = true, [11] = true }
encounter.WEAPON_ATTACKS = { ["Stormstrike"] = true }
function encounter.immune_held(me, id, target)
    return encounter.SPELL_CLASSES[current_class] == true and unit(me, "can_attack", target) == true
        and not encounter.WEAPON_ATTACKS[safe(core.spell_book.get_spell_name, id) or ""]
        and decisions.spell_immune(target)
end
opt.immune_held = encounter.immune_held             -- cast() asks through opt.pull_safe

--- Strip a magic buff off our enemy. True when the spell went out.
function encounter.purge(me, target, now)
    local ranks = profiles.purges[current_class]
    if not ranks or not target or now < (encounter.purge_at or 0) or unit(me, "can_attack", target) ~= true
        or unit(target, "is_in_combat") ~= true or encounter.controlled(target)
        or not decisions.purgeable(target) then return false end
    local max, mana = unit(me, "get_max_power", 0), unit(me, "get_power", 0)
    if max and max > 0 and mana and mana * 100 < encounter.MANA_BIG * max then return false end
    for _, id in ipairs(ranks) do
        if known(id) then
            if cast({ id }, target, me, now) ~= "cast" then return false end
            encounter.purge_at = now + 3                  -- let the buff drop before another try
            return true
        end
    end
    return false
end

-- 0.12.0 (user: "pause navigation for movement-impairing debuffs"). IZI's crowd-control
-- readers (live stub common/izi_sdk.lua: is_stunned / is_rooted / is_feared / is_sapped /
-- is_cycloned / is_disoriented, min_remaining_ms 0 = while any is left), then the native loss
-- of control (game_object:get_loss_of_control_info, enums.loss_of_control_type). A slow does
-- not stop movement and does not pause it. Returns the kind, or nil.
encounter.IMPAIRING = { { "is_stunned", "stunned" }, { "is_rooted", "rooted" }, { "is_feared", "feared" },
    { "is_sapped", "sapped" }, { "is_cycloned", "cycloned" }, { "is_disoriented", "disoriented" } }
encounter.LOC_MOVEMENT = { "STUN", "STUN_MECHANIC", "ROOT", "FEAR", "FEAR_MECHANIC", "CONFUSE", "CHARM", "POSSES" }
function encounter.movement_impaired(me)
    if not alive(me) then return nil end
    for _, row in ipairs(encounter.IMPAIRING) do
        if unit(me, row[1], 0) == true then return row[2] end
    end
    local info = unit(me, "get_loss_of_control_info")
    local kinds = (require("common/enums") or {}).loss_of_control_type
    if type(info) == "table" and info.valid == true and type(kinds) == "table" then
        for _, name in ipairs(encounter.LOC_MOVEMENT) do
            if kinds[name] ~= nil and info.type == kinds[name] then return name:lower() end
        end
    end
    return nil
end

--- Every update: tell the navigation adapter, log the change once. The kind, or nil.
function encounter.track_impairment(me)
    local kind = encounter.movement_impaired(me)
    if nav.set_impaired(kind ~= nil) then
        note("impaired", kind and ("Cannot move (" .. kind .. "): navigation paused.")
            or "Free to move again: navigation resumes.")
    end
    encounter.impaired = kind
    return kind
end

-- 0.12.0 INTERRUPTS (user: "scan all nearby enemies engaged with the party, casts and
-- channels; Rank 1 Earth Shock first; closest to completion first, dangerous casts first;
-- no Earth Shock for damage while an interrupt is pending; Enable Interrupts box").
-- A candidate: alive, in combat, attackable, not crowd-controlled or immune, fighting the
-- party (the tank's fight, or its target / its spell's target is one of us), within
-- INTERRUPT_YD, casting or channelling an interruptible spell with at least
-- INTERRUPT_MIN_MS left. A cast we already interrupted (same caster, spell and end time) is
-- not shocked again. Dangerous, where the game says so reliably: a spell on the enemy's own
-- side (a heal or buff - its target is attackable by us), or one aimed at an ally at
-- INTERRUPT_DANGER_HP or less.
encounter.INTERRUPT_YD, encounter.INTERRUPT_MIN_MS, encounter.INTERRUPT_DANGER_HP = 45, 150, 0.40
encounter.INTERRUPT_RESENT_S = 2
encounter.interrupt_sent = {}
function encounter.interrupts_on()
    return opt.interrupts:get_state() ~= false
end

-- 0.67.0 (audit R6 / R7). A kick goes at a random point KICK_FROM..KICK_TO of the cast (rolled once per cast; timed
-- from when the cast was first seen, core.time, and the remaining ms read then - no unit guess about the client's
-- start / end times). At once for a dangerous cast or in the last KICK_LATE_MS before the Casting tab's margin.
-- The delay also lets a party member's instant kick land first: the cast is then gone before our turn.
-- DANGER_SPELLS: enemy heals and control spells that turn a pull (by the client's spell name).
encounter.KICK_FROM, encounter.KICK_TO, encounter.KICK_LATE_MS = 0.35, 0.75, 400
encounter.DANGER_SPELLS = {
    ["Heal"] = true, ["Lesser Heal"] = true, ["Greater Heal"] = true, ["Flash Heal"] = true, ["Renew"] = true,
    ["Prayer of Healing"] = true, ["Holy Light"] = true, ["Flash of Light"] = true, ["Healing Wave"] = true,
    ["Lesser Healing Wave"] = true, ["Chain Heal"] = true, ["Healing Touch"] = true, ["Regrowth"] = true,
    ["Rejuvenation"] = true, ["Dark Mending"] = true, ["Fear"] = true, ["Psychic Scream"] = true,
    ["Howl of Terror"] = true, ["Polymorph"] = true, ["Hex"] = true, ["Mind Control"] = true, ["Sleep"] = true,
    ["Hibernate"] = true, ["Banish"] = true, ["Shadow Bolt Volley"] = true, ["Frostbolt Volley"] = true,
    ["Chain Lightning"] = true, ["Arcane Explosion"] = true, ["Blast Wave"] = true, ["Pyroblast"] = true,
}
encounter.kick_seen = {}
--- 0.67.0: is this cast due for a kick now? row: key, remaining (ms), danger.
function encounter.kick_due(row, now)
    -- 0.70.0: recorded before the box check too - the party's kick sharing times its backup from the first sight
    local seen = encounter.kick_seen[row.key]
    if not seen then
        seen = { at = now, left = row.remaining, roll = encounter.KICK_FROM + math.random() * (encounter.KICK_TO - encounter.KICK_FROM) }
        encounter.kick_seen[row.key] = seen
    end
    -- 0.78.0 (user 2026-12-12: "interrupt without any hesitation"): every kick goes at once - the 0.67.0 random
    -- point into the cast (KICK_FROM..KICK_TO, the Spells tab's "random delay" box) is gone. Party kick sharing
    -- (kick_turn) still leaves a cast another party kicker owns to that kicker.
    return true
end
-- 0.70.0 (user: "interrupts targets correctly"): several Auto Dungeon characters in one party share the kicks -
-- one owner per cast (party_tactics.kick_owner), the others only back it up at the end of the cast
encounter.KICK_SHARE = true
--- The GUID of the party kicker that owns this cast, nil when the kicks are not shared (fewer than two kickers)
function encounter.kick_owner(me_id, caster_pos, key)
    if not encounter.KICK_SHARE then return nil end
    local rows = {}
    for _, ally in ipairs(encounter.member_units or {}) do
        rows[#rows + 1] = { guid = unit(ally, "get_guid"), class = unit(ally, "get_class"),
            role = unit(ally, "get_group_role"), pos = unit(ally, "get_position"), alive = alive(ally) }
    end
    local list = encounter.tactics.kickers(rows, caster_pos, me_id, #interrupt_spells > 0,
        unit(encounter.current_tank, "get_guid"))
    if #list < 2 then return nil end
    return encounter.tactics.kick_owner(key, list)
end
--- 0.70.0: is it this character's turn to kick the cast (kick_due timing, then the party's sharing)?
function encounter.kick_turn(row, me_id, caster_pos, now)
    local due = encounter.kick_due(row, now)
    local owner = encounter.kick_owner(me_id, caster_pos, row.key)
    row.share = owner == nil and "solo" or (owner == me_id and "owner" or "backup")    -- 0.71.0: kick.sent field
    if owner == nil or owner == me_id then return due end
    local seen = encounter.kick_seen[row.key]
    local allowed = encounter.tactics.share_allows(owner, me_id, row, seen and seen.at, now,
        tonumber(opt.tune_kick_ms:get()) or encounter.INTERRUPT_MIN_MS)
    if not allowed then note("kick_share", "A party member owns this interrupt - backing it up at the end of the cast.") end
    return allowed
end
function encounter.interrupt_candidates(me, pack, now)
    local rows, members = {}, encounter.member_ids or {}
    local origin, me_id = unit(me, "get_position"), unit(me, "get_guid")
    if not origin then return rows end
    for key, until_t in pairs(encounter.interrupt_sent) do
        if now >= until_t then encounter.interrupt_sent[key] = nil end
    end
    for key, seen in pairs(encounter.kick_seen) do
        if now - seen.at > 15 then encounter.kick_seen[key] = nil end
    end
    for _, enemy in ipairs(pack or {}) do
        local guid = unit(enemy, "get_guid")
        local channel = unit(enemy, "is_channelling_spell") == true
        if guid and (channel or unit(enemy, "is_casting_spell") == true) and alive(enemy)
            and unit(enemy, "is_in_combat") == true and unit(enemy, "is_active_spell_interruptable") == true
            and unit(me, "can_attack", enemy) == true and not encounter.controlled(enemy)
            and not decisions.blocked(enemy) then
            local victim = unit(unit(enemy, "get_target"), "get_guid")
            local aimed = unit(enemy, "get_active_spell_target")
            local aimed_id = unit(aimed, "get_guid")
            local engaged = encounter.tank_engaged(encounter.current_tank, enemy) or victim == me_id
                or (victim ~= nil and members[victim] ~= nil) or (aimed_id ~= nil and members[aimed_id] ~= nil)
            local remaining = unit(enemy, "get_channeling_or_casting_remaining_ms")
            local pos = unit(enemy, "get_position")
            -- 0.48.0: the Casting tab's interrupt timing / danger sliders (defaults = the constants)
            if engaged and type(remaining) == "number"
                and remaining >= (tonumber(opt.tune_kick_ms:get()) or encounter.INTERRUPT_MIN_MS)
                and pos and distance(origin, pos) <= encounter.INTERRUPT_YD ^ 2 then
                local spell = unit(enemy, channel and "get_active_channel_spell_id" or "get_active_spell_id")
                local ends = unit(enemy, channel and "get_active_channel_cast_end_time" or "get_active_spell_cast_end_time")
                local key = guid .. ":" .. tostring(spell) .. ":" .. tostring(ends)
                if not encounter.interrupt_sent[key] then
                    local danger = (aimed ~= nil and unit(me, "can_attack", aimed) == true)
                        or (aimed_id ~= nil and members[aimed_id] ~= nil and hp(aimed) <= (tonumber(opt.tune_kick_danger:get()) or encounter.INTERRUPT_DANGER_HP * 100) / 100)
                        or encounter.DANGER_SPELLS[safe(core.spell_book.get_spell_name, spell) or ""] == true   -- 0.67.0 (R7)
                    local row = { unit = enemy, guid = guid, key = key, remaining = remaining,
                        channel = channel, danger = danger == true }
                    if encounter.kick_turn(row, me_id, pos, now) then rows[#rows + 1] = row end  -- 0.67.0 (R6), 0.70.0 shared
                end
            end
        end
    end
    return decisions.interrupt_rank(rows)
end

--- 0.12.0: an interrupt is pending (set by encounter.utility this tick): a Shaman's damage
--- shocks wait, they share Earth Shock's cooldown.
function encounter.shocks_held(now)
    return current_class == 7 and encounter.interrupt_pending ~= nil
        and now - encounter.interrupt_pending <= 0.3 and encounter.interrupts_on()
end

--- 0.12.0: cast() asks through opt.pull_safe. The interrupt itself always goes; with the box
--- off no interrupt-only spell goes out; while an interrupt is pending no damage shock does.
function encounter.interrupt_held(me, id)
    if encounter.interrupting ~= nil and encounter.interrupting == id then return false end
    local name = safe(core.spell_book.get_spell_name, id) or ""
    local names, shocks = encounter.rotation.INTERRUPT_NAMES, encounter.rotation.SHOCKS
    if not encounter.interrupts_on() and names and names[name] then return true end
    return shocks ~= nil and shocks[name] == true and encounter.shocks_held(core.time())
end
opt.interrupt_held = encounter.interrupt_held

--- 0.12.0 (user: "after the attempt resume attacking the previous enemy if it remains alive,
--- attackable and safe; otherwise the lowest-health engaged enemy"). The interrupt is cast at
--- the caster directly (izi cast_safe on the unit - we do not change the selected target);
--- if the client selected the caster anyway, the enemy we fought before (by GUID) is selected
--- again within RESTORE_S. Otherwise the usual choice (encounter.focus_target: lowest health
--- among the party's fight, never an unpulled enemy) stands.
encounter.RESTORE_S = 3
encounter.KICK_AFTER_OWN_MS, encounter.KICK_GCD_HOLD_MS = 200, 1700
function encounter.restore_target(me, target, now)
    local r = encounter.after_interrupt
    if not r then return target end
    local previous = r.unit
    if now > r.until_t or not previous or unit(previous, "get_guid") ~= r.guid or not alive(previous)
        or unit(me, "can_attack", previous) ~= true or unit(previous, "is_in_combat") ~= true
        or encounter.controlled(previous) or decisions.blocked(previous) then
        encounter.after_interrupt = nil
        return target
    end
    -- 0.67.0 (audit R10): the game target is still the previous enemy (the interrupt went out without changing it):
    -- nothing to restore - it held the old enemy for RESTORE_S and undid this tick's focus switch
    if unit(unit(me, "get_target"), "get_guid") == r.guid then
        encounter.after_interrupt = nil
        return target
    end
    encounter.after_interrupt = nil
    note("restore", "Interrupt done: back on " .. (unit(previous, "get_name") or "the previous enemy") .. ".")
    encounter.focus_unit, encounter.focus_guid = previous, r.guid
    return previous                                  -- sync_target selects it this update
end

-- 0.10.19 (user: Elemental should step within 20 yd of a casting enemy to interrupt it):
-- Elemental stands up to 28 yd back, Earth Shock reaches 20. When the interrupt is ready
-- apart from range (izi is_castable_to_unit with skip_range, live stub common/izi_sdk.lua),
-- the enemy is within 45 yd and its cast lasts long enough to walk in (STEP_IN_SPEED yd/s),
-- one chase walk (nav.follow) goes to STEP_IN_MARGIN yd inside the spell's maximum_range
-- (20 when unknown), on this tick's safe map. The walk ends when the cast does (valid).
encounter.STEP_IN_MARGIN, encounter.STEP_IN_SPEED, encounter.STEP_IN_MAX_YD = 4, 7, 45
-- 0.70.0: every ranged spec whose interrupt reaches less far than it stands - Elemental (Earth Shock 20 yd), any Mage
-- (Counterspell 30 yd), Shadow (Silence 20 yd). Enhancement, healers and melee never step in. The spot must be inside
-- the combat leash of the tank, like every fight spot (encounter.leashed_spot).
encounter.STEP_IN = { [7] = { [262] = true }, [8] = true, [5] = { [258] = true } }
function encounter.interrupt_step(me, enemy, id, now)
    local allowed = encounter.STEP_IN[current_class]
    if allowed ~= true and not (type(allowed) == "table" and allowed[current_spec]) then return false end
    local ctx = encounter.rest_context
    if not ctx or ctx.now ~= now or not ctx.safe_point then return false end
    local spell = safe(izi.spell, id)
    if not spell or safe(spell.is_learned, spell) ~= true or safe(spell.is_castable_to_unit, spell, enemy,
        { skip_moving = true, skip_facing = true, skip_range = true }) ~= true then return false end
    local origin, pos = unit(me, "get_position"), unit(enemy, "get_position")
    if not origin or not pos then return false end
    local reach = type(spell.maximum_range) == "number" and spell.maximum_range > 0 and spell.maximum_range or 20
    local stand, gap = reach - encounter.STEP_IN_MARGIN, math.sqrt(distance(origin, pos))
    if gap <= reach or gap > encounter.STEP_IN_MAX_YD then return false end
    local remaining = unit(enemy, "get_channeling_or_casting_remaining_ms")
    if type(remaining) ~= "number" or remaining / 1000 < (gap - stand) / encounter.STEP_IN_SPEED + 0.3 then
        return false
    end
    local f = stand / gap
    local goal = vec3.new(pos.x + (origin.x - pos.x) * f, pos.y + (origin.y - pos.y) * f, pos.z + (origin.z - pos.z) * f)
    if not ctx.safe_point(goal.x, goal.y, goal.z) then return false end
    local tank = encounter.current_tank
    if tank and encounter.leashed_spot and unit(tank, "get_guid") ~= unit(me, "get_guid")
        and not encounter.leashed_spot(tank, goal.x, goal.y, goal.z) then return false end
    local guid = unit(enemy, "get_guid")
    local function valid() return unit(enemy, "get_guid") == guid and interruptible(enemy) end
    return nav.follow(origin, goal, ctx.safe_point, now, valid, true) == true
end

-- 0.12.0 (user: "add the Universal Kicks block filter"). The Universal Kicks plugin interrupts
-- on its own; while Auto Dungeon runs it owns interrupts (its Rank 1 Earth Shock and the
-- Enable Interrupts box), so one block filter (live stub common/utility/kick_external_filters_
-- helper.lua, colon methods) stops Universal Kicks then and lets it work again when Auto Dungeon
-- is stopped or paused. Registered once when the plugin is there (checked every KICK_CHECK_S, so
-- a plugin loaded later or reloaded is found); only our own filter is ever removed, on unload.
encounter.KICK_FILTER, encounter.KICK_CHECK_S = "auto_dungeon_interrupts", 5
encounter.kick_block, encounter.kick_next = false, 0
function encounter.kick_filter(_, _, _, _, _)
    if encounter.kick_block then return false, "auto_dungeon" end
    return true
end
function encounter.kick_helper()
    if encounter.kicks == nil then
        local ok, helper = pcall(require, "common/utility/kick_external_filters_helper")
        encounter.kicks = ok and type(helper) == "table" and helper or false
    end
    return encounter.kicks or nil
end
function encounter.kick_filter_tick(now, running)
    encounter.kick_block = running == true and encounter.interrupts_on()
    if now < encounter.kick_next then return end
    encounter.kick_next = now + encounter.KICK_CHECK_S
    local kicks = encounter.kick_helper()
    if not kicks or safe(kicks.is_available, kicks) ~= true then
        encounter.kick_registered = false
        return
    end
    if encounter.kick_registered then
        local active = safe(kicks.list, kicks)
        if type(active) ~= "table" or active[encounter.KICK_FILTER] ~= nil then return end
        encounter.kick_registered = false                    -- the plugin was reloaded: ours is gone
    end
    if safe(kicks.register, kicks, encounter.KICK_FILTER, encounter.kick_filter,
        { type = "block", label = "Auto Dungeon owns interrupts" }) == true then
        encounter.kick_registered = true
        note("kicks", "Universal Kicks waits while Auto Dungeon handles interrupts.")
    end
end
function encounter.kick_filter_release()
    encounter.kick_block = false
    local kicks = encounter.kicks
    if encounter.kick_registered and kicks then safe(kicks.unregister, kicks, encounter.KICK_FILTER) end
    encounter.kick_registered = false
end

function encounter.utility(me, target, pack, now)
    if unit(me, "is_in_combat") == true then
        if corpse then nav.release() corpse = nil end
        encounter.interrupt_pending = nil
        if #interrupt_spells == 0 or not encounter.interrupts_on() then return end
        local previous, previous_guid = target, unit(target, "get_guid")
        -- stunned, feared...: nothing can be cast; rooted: casts go, turning too
        local frozen = encounter.impaired ~= nil and encounter.impaired ~= "rooted"
        local function interrupt(row)
            local enemy = row.unit
            for _, id in ipairs(interrupt_spells) do
                local spell = safe(izi.spell, id)
                -- pending: the interrupt is learned and could go apart from the GCD (shocks wait)
                local handle = type(spell) == "table" or type(spell) == "userdata"
                if handle and safe(spell.is_learned, spell) == true and safe(spell.is_castable_to_unit, spell, enemy,
                    { skip_moving = true, skip_facing = true, skip_gcd = true }) == true then
                    encounter.interrupt_pending = now
                end
                local channelling = unit(me,"is_channelling_spell") == true
                local casting = unit(me,"is_casting_spell") == true or channelling
                local remaining = row.remaining
                -- 0.67.0 (audit R9 / channel): our own channel (Blizzard names no unit target) may be broken for a kick;
                -- a cast of ours that lands KICK_AFTER_OWN_MS before the enemy's ends is let finish, the kick follows
                local mine_left = not channelling and unit(me, "get_channeling_or_casting_remaining_ms") or nil
                local preempt = casting and remaining and remaining <= 1000
                    and (channelling or unit(me,"can_attack",unit(me,"get_active_spell_target")) == true)
                    and not (type(mine_left) == "number" and mine_left < remaining - (encounter.KICK_AFTER_OWN_MS or 200))
                    -- 0.71.0: our Blizzard channel (paid in full) is broken only for a dangerous cast
                    and not (row.danger ~= true and encounter.mage_aoe and encounter.mage_aoe.protects_channel(channelling))
                if casting and not preempt then return end
                -- 0.10.18: no melee-only hold (encounter.range_held) for an interrupt
                if not frozen and eligible(spell, enemy, true, preempt) then
                    if preempt then
                        if channelling and encounter.mage_aoe then encounter.mage_aoe.cancelled("kick_dangerous_cast") end
                        if nav.release() then opt.cancel_spells("interrupt hook") end
                        return true
                    end
                    if encounter.face(me, enemy, 40) then return act("face", "Facing " .. (unit(enemy, "get_name") or "a caster")) end
                    encounter.interrupting = id          -- cast() -> opt.pull_safe -> range_held / interrupt_held
                    local sent = cast({id}, enemy, me, now)
                    encounter.interrupting = nil
                    if sent == "cast" then
                        encounter.interrupt_sent[row.key] = now + encounter.INTERRUPT_RESENT_S
                        encounter.interrupt_pending = nil
                        if previous_guid and previous_guid ~= row.guid then
                            encounter.after_interrupt = { unit = previous, guid = previous_guid,
                                until_t = now + encounter.RESTORE_S }
                        end
                        if encounter.log_kick then encounter.log_kick(id, enemy, row) end     -- 0.71.0: kick.sent
                        return act("interrupt", "Interrupting " .. (unit(enemy, "get_name") or "a caster"))
                    end
                    if sent then return true end         -- holding still for it
                elseif not frozen and not preempt and encounter.interrupt_step
                    and encounter.interrupt_step(me, enemy, id, now) then
                    return act("move", "Stepping in to interrupt " .. (unit(enemy, "get_name") or "a caster"))
                end
            end
            -- 0.67.0 (audit R8): the kick is ready apart from the global cooldown and the cast lasts past it: nothing
            -- else is started meanwhile (a new nuke would have to be cancelled for the kick)
            -- (a Shaman's pending shock already holds its damage shocks: encounter.shocks_held)
            if current_class ~= 7 and encounter.interrupt_pending == now and not frozen
                and unit(me, "is_casting_spell") ~= true and unit(me, "is_channelling_spell") ~= true
                and (row.remaining or 0) > (encounter.KICK_GCD_HOLD_MS or 1700) then
                return act("interrupt", "Waiting to interrupt " .. (unit(enemy, "get_name") or "a caster"))
            end
        end
        for _, row in ipairs(encounter.interrupt_candidates(me, pack, now)) do
            if interrupt(row) then return true end
        end
        return
    end
    if #imbue_spells == 0 or unit(me, "is_in_combat") ~= false or now < next_imbue
        or unit(me, "is_mounted") ~= false then return end
    next_imbue = now + 5
    local slot = unit(me, "get_item_at_inventory_slot", 16)
    local item = slot and slot.object
    local remaining = unit(item, "item_enchant_expiration")
    local spell = imbue_spells[1]
    local main_needed
    if current_class == 7 and current_spec == 263 then
        main_needed = profiles.windfury_needs_refresh(spell, unit(item, "item_enchant_id"), remaining)
    else
        main_needed = remaining == 0
    end
    if main_needed then
        if cast({spell}, me, me, now) == "cast" then
            next_imbue = now + 30
            return act("buff", "Applying a weapon imbue")
        end
        return
    end
    -- audit D8: a dual-wield Enhancement off hand. The client puts a repeat
    -- imbue on the off hand once the main hand has it; an off-hand item that
    -- never takes one (a shield, an off-hand frill) is left alone after two tries.
    if not (current_class == 7 and current_spec == 263) then return end
    local off_slot = unit(me, "get_item_at_inventory_slot", 17)
    local off = off_slot and off_slot.object
    local off_id = unit(off, "get_item_id")
    if not off_id or unit(off, "item_enchant_expiration") ~= 0 then return end
    encounter.off_hand_tries = encounter.off_hand_tries or {}
    local tries = encounter.off_hand_tries[off_id] or 0
    if tries >= 2 then return end
    local off_spell = imbue_spells[2] or spell
    if cast({off_spell}, me, me, now) == "cast" then
        encounter.off_hand_tries[off_id] = tries + 1
        next_imbue = now + 30
        return act("buff", "Applying the off-hand imbue")
    end
end

--- 0.66.0: why a chosen corpse was given up, in the session log (once per corpse and reason)
function encounter.loot_drop(why)
    if not corpse then return end
    local key = tostring(corpse.id) .. "|" .. why
    if encounter.loot_dropped ~= key then
        encounter.loot_dropped = key
        safe(opt.log.line, "loot", "left " .. tostring(unit(corpse.unit, "get_name") or "a corpse") .. ": " .. why)
    end
end
function encounter.loot(me, origin, safe_point, now, key, assisting)
    if loot_map ~= key then
        if corpse then encounter.loot_drop("the map key changed") end
        corpse, next_corpse_scan, loot_map, skipped_corpses = nil, 0, key, {}
    end
    if assisting or not opt.loot:get_state() or unit(me, "is_in_combat") ~= false
        or unit(me, "is_mounted") ~= false then
        if corpse then
            encounter.loot_drop(assisting and "assisting" or unit(me, "is_in_combat") ~= false and "in combat" or "not lootable now")
            nav.release()
        end
        corpse = nil
        return
    end
    -- 0.11.0 (user: "when the corpse has an item that will be rolled on do not spam loot the
    -- dead corpse; once the corpse is looted continue to the next action without waiting for
    -- the item to be rolled for"): the roll item keeps the corpse lootable. Once the game
    -- accepted our loot request the corpse is done for this dungeon (LOOTED), whatever it
    -- still holds; LOOT_SETTLE s later we move on.
    if corpse and corpse.looted_at and now >= corpse.looted_at + encounter.LOOT_SETTLE then
        skipped_corpses[corpse.id] = encounter.LOOTED
        corpse = nil
        next_corpse_scan = 0
    end
    if corpse and (now >= corpse.deadline or unit(corpse.unit, "can_be_looted") ~= true) then
        if now >= corpse.deadline then
            skipped_corpses[corpse.id] = now + 30
            encounter.loot_drop("not reached in 8 s")
        end
        if corpse.looted_at then skipped_corpses[corpse.id] = encounter.LOOTED end
        nav.release()
        corpse = nil
        -- The last interaction completed: select the next corpse, or begin
        -- recovery, on this tick rather than waiting for the scan throttle.
        next_corpse_scan = 0
    end
    if not corpse and now >= next_corpse_scan then
        next_corpse_scan = now + 0.2
        for id, until_time in pairs(skipped_corpses) do
            if now >= until_time then skipped_corpses[id] = nil end
        end
        corpse = encounter.find_corpse(origin, safe_point, now)
    end
    if not corpse then return end
    local pos = unit(corpse.unit, "get_position")
    -- 0.61.0: the tank walked on: the corpse is left (we follow) rather than falling behind for it
    if pos and encounter.tank_left(origin, now) then
        encounter.loot_drop("the tank walked on")
        skipped_corpses[corpse.id] = encounter.LOOTED
        nav.release()
        corpse = nil
        return
    end
    if not pos or not safe_point(pos.x, pos.y, pos.z) then
        encounter.loot_drop("unsafe ground")
        skipped_corpses[corpse.id] = now + 30
        nav.release()
        corpse = nil
        return true
    end
    act("loot", "Looting " .. (unit(corpse.unit, "get_name") or "a corpse"))
    if corpse.looted_at then return true end           -- looted: the window settles, then on
    if distance(origin, pos) > 4.5 * 4.5 then
        -- 0.61.0: AXIOM ends a walk within 5 yd of its goal, so a routed walk could end just outside the 4.5 yd
        -- loot reach, and a route that short is refused (cached unreachable): the corpse waited its 8 s out.
        -- The last LOOT_DIRECT_YD is one straight move_direct step (AXIOM: "for the last couple of yards").
        -- 0.64.0 (user: "avoid running into walls"): only when AXIOM says the straight line is the walk; a corpse
        -- behind a wall, door frame or pillar is walked to by route (through the doorway)
        local stepped, why = false, nil
        if distance(origin, pos) <= encounter.LOOT_DIRECT_YD ^ 2 and not nav.owns_movement() and not nav.movement_pending() then
            stepped, why = nav.direct(pos)
        end
        if not stepped and why ~= "pending" then nav.move(origin, pos, safe_point, now, key, core.time, world) end
    elseif now >= corpse.retry_at and nav.release() and unit(me, "is_moving") == false then
        if corpse.tries >= 3 then
            skipped_corpses[corpse.id], corpse = now + 30, nil
            return true
        end
        -- only a request the game refused is tried again
        if safe(core.input.loot_object, corpse.unit, true) == true then corpse.looted_at = now end
        corpse.tries, corpse.retry_at = corpse.tries + 1, now + 0.3
    end
    return true
end
encounter.LOOT_SETTLE, encounter.LOOTED = 0.5, math.huge
encounter.LOOT_YD, encounter.LOOT_FOUGHT_YD = 35, 60         -- 0.53.0
-- 0.61.0 (user: "not looting quickly enough ... falling behind the tank"): a corpse is looted only within
-- LOOT_TANK_YD of the tank; one being looted is left when the walking tank is LOOT_LEAVE_YD from us.
-- LOOT_DIRECT_YD: the last stretch to a corpse is a straight move_direct step.
-- 0.83.0 (follow audit F2, logs 2026-12-12/13: tank 12-76 yd ahead in 25-55 % of idle snapshots; at equal run speed a gap
-- opened while the tank walks only closes when it stops): while the tank walks, a corpse within 15 yd of it (was 30) and
-- the loot left when the tank is 20 yd from us (was 35). The 5 yd between them keeps the 0.66.0 no-flip-flop margin.
encounter.LOOT_TANK_YD, encounter.LOOT_LEAVE_YD, encounter.LOOT_DIRECT_YD = 15, 20, 7

--- The tank's position, or nil (unknown, or we are the tank).
function encounter.tank_pos()
    local tank = encounter.current_tank
    local me = safe(izi.me)
    if not tank or (me and unit(tank, "get_guid") == unit(me, "get_guid")) then return nil end
    return unit(tank, "get_position")
end

--- 0.61.0: the tank walks on and is LOOT_LEAVE_YD or more from `origin`.
function encounter.tank_left(origin, now)
    local pos = encounter.tank_pos()
    return pos ~= nil and origin ~= nil and encounter.party_moving(now)
        and distance(origin, pos) >= encounter.LOOT_LEAVE_YD ^ 2
end
-- 0.53.0 (user: "loot all targets after combat"): an enemy of our fights is looted out to
-- LOOT_FOUGHT_YD (a pack dragged around, a corpse left when the next pull came); others to 35 yd.
-- The nearest corpse first, so the walk is short. 0.59.0: its own function - the rest asks it too (no walk, no state).
function encounter.find_corpse(origin, safe_point, now)
    local nearest, found, fought = math.huge, nil, encounter.fought or {}
    local tank_at = encounter.tank_pos()                   -- 0.61.0: only corpses near the tank
    for _, obj in ipairs(safe(core.object_manager.get_all_objects) or {}) do
        if unit(obj, "can_be_looted") == true and unit(obj, "is_dead_or_ghost") == true then
            local id, pos = unit(obj, "get_guid"), unit(obj, "get_position")
            local d2 = pos and distance(origin, pos)
            local reach = (id and fought[id]) and encounter.LOOT_FOUGHT_YD or encounter.LOOT_YD
            if id and not skipped_corpses[id] and d2 and d2 <= reach * reach and d2 < nearest
                -- 0.66.0 (user: "after combat the player instantly navigates to dead targets and begins looting"; log
                -- 19:28: one corpse alternated with follow walks for 8 s as it crossed LOOT_TANK_YD of a moving tank):
                -- the tank limit applies only while the tank walks; a standing tank's corpses are all looted
                and (not tank_at or not encounter.party_moving(now) or distance(tank_at, pos) <= encounter.LOOT_TANK_YD ^ 2)
                and safe_point(pos.x, pos.y, pos.z) then
                nearest, found = d2, {unit = obj, id = id, deadline = now + 8, retry_at = now, tries = 0}
            end
        end
    end
    return found
end
--- 0.59.0: a corpse is being looted or waits to be (Loot on, out of combat, not mounted); no walk, no state change.
--- Scanned at most every 0.5 s.
function encounter.corpse_waiting(me, origin, safe_point, now)
    if not opt.loot:get_state() or unit(me, "is_in_combat") ~= false or unit(me, "is_mounted") ~= false then return false end
    if corpse then return true end
    if encounter.corpse_seen and now >= encounter.corpse_seen.at and now - encounter.corpse_seen.at < 0.5 then
        return encounter.corpse_seen.found
    end
    local found = encounter.find_corpse(origin, safe_point, now) ~= nil
    encounter.corpse_seen = {at = now, found = found}
    return found
end
encounter.FOUGHT_KEEP_S = 180      -- 0.53.0: a fight's enemies are kept 3 min (a late loot flag is looted once phase ends)
--- 0.53.0: the enemies of a fight, by GUID, so each of their corpses is looted afterwards.
function encounter.note_fought(pack, now)
    encounter.fought = encounter.fought or {}
    for guid, until_time in pairs(encounter.fought) do
        if now >= until_time then encounter.fought[guid] = nil end
    end
    for _, enemy in ipairs(pack or {}) do
        local guid = unit(enemy, "get_guid")
        if guid then encounter.fought[guid] = now + encounter.FOUGHT_KEEP_S end
    end
end

-- 0.53.0 (user: "if party is in combat but player health or mana is =< 20% then eat/drink before starting
-- DPS"): the party fights and we are out of combat: at or under the Resting tab's "in a party fight" line
-- for health or mana we eat / drink first (to the normal Rest lines, then join); above it we join at once.
function encounter.low_for_fight(me)
    local health, mana = encounter.rest_levels(me)
    local line = opt.fight_rest:get()
    return health <= line or (mana ~= nil and mana <= line)
end

-- The leader pulled while this character eats or drinks: keep consuming
-- until health and mana are full instead of standing up into the fight.
-- It ends at once when something attacks this character (the game breaks
-- the meal then anyway), when Eat / Drink is off, or for a healer when an
-- ally falls to 30% health.
function encounter.finish_meal(me, members, role, fight_on, leader)
    encounter.rest_waiting = false                         -- 0.52.0: set again below while it waits
    -- 0.7.0: under the lines we rest before joining the next fight, loot first
    if not opt.rest:get_state() or encounter.phase == "loot" then return false end
    -- 0.7.1: the fight has just ended (phase still "combat", nothing left fighting): let
    -- begin_phase turn it into looting first - resting here skipped every corpse
    if encounter.phase == "combat" and not fight_on then return false end
    if unit(me, "is_in_combat") ~= false then return false end
    if role == "healer" then
        for _, ally in ipairs(members or {}) do
            if hp(ally) <= 0.30 then return false end
        end
    end
    local now = core.time()
    if encounter.rest_ready(me) then
        encounter.stand_up(me)
        return false
    end
    if not encounter.mid_meal(me) and not encounter.mage_drinking(me) and encounter.left_behind(me, leader, now) then
        encounter.stand_up(me, true)
        return false
    end
    -- 0.53.0: the party fights: no new rest above the fight line - we join the fight
    local low = fight_on and encounter.low_for_fight(me)
    if fight_on and not low and not encounter.rest_latched and not encounter.mid_meal(me) then
        return false
    end
    -- 0.53.0: a rest in a party fight (low, or started) does not wait for the tank to stop (it stands to fight)
    local fight_rest = fight_on and (low or encounter.rest_latched == true)
    if not fight_rest and encounter.rest_deferred(me, now) then   -- 0.51.0: the party is moving
        encounter.stand_up(me, true)
        encounter.rest_waiting = encounter.rest_latched or encounter.rest_below(me)   -- 0.52.0: shown in the status
        return false
    end
    encounter.rest_waiting = false
    -- the tank fights: a started rest above the lines holds only while food or drink is being
    -- consumed (standing up then wastes it); otherwise we join the fight
    if fight_on and not encounter.mid_meal(me) and not encounter.mage_drinking(me) and not encounter.rest_below(me) then
        encounter.stand_up(me)
        return false
    end
    -- 0.11.0: a rest starts only under a line, REST_DELAY s after the fight
    local started = encounter.rest_start(me, now)
    if started == "wait" then encounter.resting = false return true end
    if not started then return false end
    encounter.rest_lines(me)
    local holding, err = encounter.rotation.recover(me, false)
    encounter.resting = holding == true
    return err == nil
end

--- 0.9.8: the enemy is fighting the tank - it targets the tank, the tank targets it, or the
--- tank is on its threat list. Never an enemy out of combat.
function encounter.tank_engaged(tank, enemy)
    if unit(enemy, "is_in_combat") ~= true then return false end
    local tank_id, enemy_id = unit(tank, "get_guid"), unit(enemy, "get_guid")
    if not tank_id or not enemy_id then return false end
    if unit(unit(enemy, "get_target"), "get_guid") == tank_id then return true end
    if unit(unit(tank, "get_target"), "get_guid") == enemy_id then return true end
    local threat = unit(tank, "get_threat_situation", enemy)
    return type(threat) == "table" and ((tonumber(threat.threat_percent) or 0) > 0 or (tonumber(threat.status) or 0) > 0)
end

--- 0.9.8: nothing out of combat (or crowd-controlled) within 10 yd of `center` - an area spell
--- there would pull or break it.
function encounter.aoe_safe(center)
    local at = unit(center, "get_position")
    if not at then return false end
    for _, enemy in ipairs(safe(izi.enemies, 40) or {}) do
        local pos = alive(enemy) and unit(enemy, "get_position")
        if pos and distance(at, pos) <= 10 * 10
            and (unit(enemy, "is_in_combat") ~= true or encounter.controlled(enemy)) then return false end
    end
    return true
end

--- 0.6.7: a party member within 100 yd is in combat.
function encounter.party_fighting(members, origin)
    for _, ally in ipairs(members or {}) do
        local pos = unit(ally, "get_position")
        if pos and unit(ally, "is_in_combat") == true and distance(origin, pos) <= 100 * 100 then return true end
    end
    return false
end

function encounter.begin_phase(me, leader, pack, now, party_fighting)
    local fighting = party_fighting or unit(me, "is_in_combat") == true or unit(leader, "is_in_combat") == true or #pack > 0
    if fighting then
        if encounter.phase ~= "combat" then
            nav.release()
            corpse = nil
            totem_order.begin_fight(deployed_totems)     -- each totem once per fight
            encounter.big_fight = encounter.boss_fight == true   -- ENCOUNTER_START may land before this tick
            -- 0.11.0: a Shaman opens behind the tank (encounter.opening)
            encounter.opener = current_class == 7 and { started = now } or nil
            encounter.fight_started = now                -- audit 12-05: the AoE list's pull delay
        end
        encounter.phase = "combat"
        encounter.resting = encounter.rotation.recover(me, true)
        encounter.rest_latched = false                  -- 0.11.0: a fight ends a rest
    elseif encounter.phase == "combat" then
        nav.release()
        -- 0.9.8 (user: loot at once): this tick; a loot flag may land a moment after the death
        encounter.phase, encounter.loot_after, encounter.loot_grace = "loot", now, now + 0.5
        encounter.boss_fight = false                    -- a missed ENCOUNTER_END never outlives the fight
        next_corpse_scan = 0
        -- 0.11.0: resting waits REST_DELAY s; Totemic Recall is due (encounter.totemic_recall)
        encounter.rest_from = now + encounter.REST_DELAY
        encounter.recall_until = now + encounter.RECALL_WINDOW
        encounter.opener = nil
    end
end

-- Party dispels (audit I1), in and out of combat.
function encounter.dispel(me, members, now)
    local choice = decisions.dispel_choice(members, dispel_spells)
    if not choice then return false end
    if cast({ choice.id }, choice.target, me, now) then
        return act("dispel", "Removing " .. tostring(choice.aura or "a debuff") .. " from "
            .. (unit(choice.target, "get_name") or "an ally"))
    end
    return false
end

-- Out of combat, a dead party member is brought back (audit I4).
function encounter.resurrect(me, origin, now)
    if #resurrect_spells == 0 or unit(me, "is_in_combat") ~= false then return false end
    for _, entry in ipairs(safe(core.object_manager.get_party_members) or {}) do
        local ally = entry.object
        local pos = unit(ally, "get_position")
        if ally and unit(ally, "is_dead_or_ghost") == true and pos and distance(origin, pos) <= 30^2
            and cast(resurrect_spells, ally, me, now) then
            return act("resurrect", "Resurrecting " .. (entry.name or "an ally"))
        end
    end
    return false
end

function encounter.finish_phase(me, leader, origin, safe_point, now, key, members, role)
    if encounter.phase == "combat" then return false end
    -- mid-meal only an ally close to death makes us stand up (0.10.8)
    -- 0.11.0: the same for a started rest between two items or waiting for regeneration
    local drinking_mage = encounter.mage_drinking(me) and not encounter.rest_deferred(me, now)   -- 0.51.0
    local sitting = encounter.mid_meal(me) or (encounter.rest_latched == true and opt.rest:get_state() == true
        and unit(me, "is_in_combat") == false and not encounter.rest_ready(me))
    if sitting and not drinking_mage then
        for _, ally in ipairs(members or {}) do
            if hp(ally) <= 0.30 and unit(ally, "is_dead_or_ghost") ~= true then sitting = false end
        end
    end
    if sitting then
        -- 0.59.0 (user: "ensure the dead mobs are looted, Eating/Drinking logic runs before starting combat again"):
        -- a rest latches REST_DELAY (0.75 s) after the fight, often before the last corpse's loot flag arrives, and
        -- the corpse then waited out the whole meal - and the next pull. Until food or drink is being consumed, a
        -- lootable corpse comes first; then the rest goes on.
        -- (the rest stands aside; heals, then the loot branch below, run as usual)
        local loot_first = not encounter.mid_meal(me) and encounter.corpse_waiting ~= nil
            and encounter.corpse_waiting(me, origin, safe_point, now)
        -- left behind (recover answers false): the rest waits while we catch up
        if not loot_first and (encounter.recover(me, leader) or encounter.mid_meal(me) or drinking_mage) then
            return act("rest", encounter.rest_walking and "Moving to the tank before resting" or encounter.resting and "Eating / drinking" or "Waiting for health / mana")
        end
    end
    if encounter.totemic_recall(me, members, origin, now) then return act("totem", "Totemic Recall") end
    if encounter.resurrect(me, origin, now) then return true end
    -- Heal the group before sitting down: a healer must not start drinking
    -- while the tank stands at half health between pulls.
    local healed, patient = encounter.heal(me, members, role, now)
    if healed then return act("heal", "Healing " .. (unit(patient, "get_name") or "an ally")) end
    if encounter.phase == "loot" and not opt.loot:get_state() then encounter.phase = "recovery" end
    if encounter.phase == "loot" then
        if now < encounter.loot_after or (not corpse and now < next_corpse_scan) then return true end
        if encounter.loot(me, origin, safe_point, now, key, false) then return true end
        if not corpse and now < (encounter.loot_grace or 0) then return true end
        encounter.phase = "recovery"
        -- 0.66.0 (user: "After looting the rest routine instantly runs"): no REST_DELAY left once the looting is done
        if not encounter.rest_from or encounter.rest_from > now then encounter.rest_from = now end
    elseif encounter.loot(me, origin, safe_point, now, key, false) then   -- 0.59.0: also in recovery (late loot flags)
        return true
    end
    if encounter.recover(me, leader) then
        return act("rest", encounter.rest_walking and "Moving to the tank before resting" or encounter.resting and "Eating / drinking" or "Waiting for health / mana")
    end
    encounter.phase = nil
    return false
end

-- 0.11.0 (user: "if player class == shaman after combat and enemy mobs are dead, and no party
-- members are in combat cast Totemic Recall, spell id 39636"). Once per fight, within
-- RECALL_WINDOW s of its end, only while a totem of ours stands. 36936 is the TBC id of the
-- same spell; whichever is learned is cast.
encounter.TOTEMIC_RECALL, encounter.RECALL_WINDOW = { 39636, 36936 }, 20
function encounter.totemic_recall(me, members, origin, now)
    if current_class ~= 7 or now >= (encounter.recall_until or 0) then return false end
    if unit(me, "is_in_combat") ~= false or unit(me, "is_mounted") == true
        or unit(me, "is_casting_spell") == true or unit(me, "is_channelling_spell") == true
        or encounter.party_fighting(members, origin) then return false end
    for _, enemy in ipairs(safe(izi.enemies, 40) or {}) do
        if alive(enemy) and unit(enemy, "is_in_combat") == true then return false end
    end
    local standing = false
    for slot = 1, 4 do
        local info = safe(core.spell_book.get_totem_info, slot)
        if type(info) == "table" and info.have_totem == true then standing = true end
    end
    if not standing then encounter.recall_until = nil return false end
    for _, id in ipairs(encounter.TOTEMIC_RECALL) do
        if known(id) then
            if cast({ id }, me, me, now) ~= "cast" then return false end      -- GCD: next tick
            encounter.recall_until = nil
            note("recall", "Totemic Recall: the fight is over.")
            return true
        end
    end
    encounter.recall_until = nil                         -- not learned
    return false
end

function encounter.heal(me, members, role, now)
    local allowed, ordered = nil, heal_catalog
    if encounter.preferred() then
        allowed, ordered = {}, {}
        for _, id in ipairs(rotation(current_key,"healing",defaults,healing_rotation)) do
            allowed[id] = true
            for _, spell in ipairs(heal_catalog) do
                if spell.id == id then ordered[#ordered + 1] = spell break end
            end
        end
    end
    -- Saved order breaks equivalent choices; triage still avoids overhealing
    -- and selects an emergency heal when the patient cannot wait.
    local choice = decisions.heal_choice(me,members,ordered,
        role == "healer" and heal_limit:get() or hybrid_limit:get(),allowed)
    if choice then return cast({choice.id},choice.target,me,now), choice.target end
end

-- 0.50.0: `leash` (combat): the spot in range is also within that many yards of the tank, so the
-- combat leash (below) does not walk us straight back out of range - a back-and-forth jitter.
-- 0.70.0 (user: "enemy prediction"): a moving unit is positioned for where it will be LEAD_S from now
-- (party_tactics.future_position: get_movement_direction x get_movement_speed), so a cast that starts on arrival is
-- not out of range by the time it lands; a standing unit is positioned for where it stands.
encounter.LEAD_S = 1.0
function encounter.predicted_position(target, seconds)
    local pos = unit(target, "get_position")
    if not pos then return nil end
    local moving = unit(target, "is_moving") == true
    if not moving then return pos end
    return encounter.tactics.future_position(pos, moving, unit(target, "get_movement_direction"),
        unit(target, "get_movement_speed"), seconds) or pos
end
function encounter.position(me, target, leader, origin, safe_point, now, key, minimum, maximum, leash)
    local pos, guid = unit(target,"get_position"), unit(target,"get_guid")
    if not pos or not guid or distance(origin,pos) > 60^2 then return end
    local ahead = encounter.predicted_position(target, encounter.LEAD_S) or pos
    local point = decisions.ranged_point(origin,ahead,unit(leader,"get_position"),minimum,maximum,safe_point,leash)
    if not point then return end
    return nav.move(origin,vec3.new(point.x,point.y,point.z),safe_point,now,key,core.time,world,nil,nil,function()
        local current = unit(target,"get_position")
        return alive(target) and unit(target,"get_guid") == guid and current and distance(current,pos) < 16
    end)
end

-- Mage (2026-12-02, user: "Frost Nova, then get out of melee"): an enemy hitting the Mage in
-- melee reach gets a Frost Nova (root); then the Mage walks (AXIOM, never keys) out of its
-- reach and goes on casting. Blink is left out: it jumps along the facing, and turning is not
-- done during a walk (AGENTS.md section 5). No Nova while a crowd-controlled enemy stands in
-- its radius (the Nova's damage would break it) or while it is on cooldown.
encounter.NOVA_IDS = { 1310354, 1220855, 27088, 10230, 6131, 865, 122 }   -- Frost Nova ranks, highest first (0.79.0: + Forever)
encounter.NOVA_YD, encounter.NOVA_CLEAR_YD, encounter.NOVA_BACKOFF_S = 8, 12, 6
-- Mage (2026-12-02, user: "Evocation when mana is below 5% and in combat"): in combat with the
-- Mage's mana under 5% Evocation (channel, restores mana) is cast on the Mage. A walk of ours is
-- stopped first and seen to stop (AGENTS.md section 5); nothing else is done while it channels.
encounter.EVOCATION_ID, encounter.EVOCATION_BELOW_PCT = 12051, 30   -- 0.36.0: 30% (was 5%)
function encounter.mana_agate_core(me, now, engine_owned)
    if unit(me, "get_class") ~= 8 or not alive(me) or unit(me, "is_mounted") == true
        or unit(me, "is_on_taxi") == true or unit(me, "is_casting_spell") == true
        or unit(me, "is_channelling_spell") == true or now < (encounter.agate_check or 0) then return end
    encounter.agate_check = now + 0.5
    -- 0.30.0: the best gem held is the one used; conjuring the best one is mage_supplies' job (below)
    -- 0.81.0 (user: "When Mana Pool is =< 30% then use the mana gem"): at or below 30 % mana (was under 50 %),
    -- the held gems are tried best first, so a gem on its 2 min cooldown passes to the next one held.
    if encounter.mid_meal(me) or encounter.mage_drinking(me) or now < (encounter.agate_used or 0) then return end
    local mana, maximum = unit(me, "get_power", 0), unit(me, "get_max_power", 0)
    if not encounter.supplies.gem_due(mana, maximum) then return end
    local held = encounter.supplies.held_gems({ count = function(item_id) local it = safe(izi.item, item_id) return it and safe(it.count, it) end })
    for _, item_id in ipairs(held) do
        local gem = safe(izi.item, item_id)
        if gem and use_item(gem, false) then
            encounter.agate_used = now + 3
            return "item", "Using " .. (encounter.supplies.GEM_NAMES[item_id] or "Mana Gem")
        end
    end
end

-- 0.30.0 (user: "Always Conjure the highest rank Food, Water and Mana gem"): the highest learned rank of
-- Conjure Food, Water and Mana Gem keeps its stock up; mage_supplies decides, this reads the bags and casts.
-- The gem is used best-first, and the best gem is conjured even when a lower one is held.
--- 0.61.0: the tank is more than `yards` from us.
function encounter.tank_beyond(me, yards)
    local pos, here = encounter.tank_pos(), unit(me, "get_position")
    return pos ~= nil and here ~= nil and distance(here, pos) > yards * yards
end
-- 0.79.0 (user 2026-12-13: "Add the scroll usage polestar_party logic"): scrolls.lua uses the looted / deciphered
-- scrolls (stat scrolls for every class; Mage familiars, imbues, weapon upgrades, Minor Evocation, Cryoblast, creature
-- debuffs). Never while eating / drinking or setting up a cast; a scroll with a cast time waits until we stand.
function encounter.scrolls_tick(me, now)
    if not alive(me) or unit(me, "is_mounted") == true or unit(me, "is_on_taxi") == true then return nil end
    if not encounter.scrolls_ready then
        encounter.scrolls_ready = true
        encounter.scrolls.setup({
            busy = function(player) return encounter.mid_meal(player) or encounter.mage_drinking(player)
                or opt.casting.settling(player, now) end,
            area_safe = function(u) return encounter.aoe_safe(u) end,
            log = function(text) encounter.log_event("scroll", { text = text }) end,
        })
    end
    if safe(encounter.scrolls.tick, me) == true then return "Using a scroll" end
    return nil
end
-- 0.82.0 (user 2026-12-14: "if player class is Mage and Dampen Mage spell is known then always keep the highest
-- rank active on player"): out of combat the highest learned Dampen Magic rank is cast on us when it is missing
-- or has under mage_supplies.DAMPEN_REFRESH_S left. Instant, so a walk is not stopped for it; never mid-fight
-- (no global cooldown taken from the rotation), never while eating / drinking, mounted or on a taxi.
function encounter.dampen_magic(me, now)
    if unit(me, "get_class") ~= 8 or not alive(me) or now < (encounter.dampen_next or 0) then return end
    encounter.dampen_next = now + 0.5
    local busy = unit(me, "is_in_combat") ~= false or unit(me, "is_mounted") == true or unit(me, "is_on_taxi") == true
        or unit(me, "is_casting_spell") == true or unit(me, "is_channelling_spell") == true
        or encounter.mid_meal(me) or encounter.mage_drinking(me)
    local id = encounter.supplies.dampen_plan({
        learned = function(spell_id) local s = safe(izi.spell, spell_id) return s ~= nil and safe(s.is_learned, s) == true end,
        remains = function(spell_id)
            if unit(me, "buff_up", spell_id) == true then return unit(me, "buff_remains", spell_id) end
            -- 0.84.0 (user: "if a better rank exists then do not attempt to cast"): a higher Dampen Magic rank from
            -- another Mage (or one whose rank cannot be read) counts as up for good - our lower rank would be refused
            if opt.buff_held(me, spell_id, now) then return math.huge end
            return 0
        end,
    }, { busy = busy })
    if not id then return end
    local spell = safe(izi.spell, id)
    if not eligible(spell, me, true) then return end
    if opt.casting.target(spell, id, me, "Dampen Magic") then
        encounter.dampen_next = now + 3
        return "cast", "Casting Dampen Magic"
    end
end
function encounter.mana_agate(me, now, engine_owned)
    local action, label = encounter.mana_agate_core(me, now, engine_owned)
    if action then return action, label end
    action, label = encounter.dampen_magic(me, now)
    if action then return action, label end
    if unit(me, "get_class") ~= 8 or not alive(me) or now < (encounter.supply_check or 0) then return end
    encounter.supply_check = now + 0.5
    local busy = unit(me, "is_moving") ~= false or unit(me, "is_mounted") == true or unit(me, "is_on_taxi") == true
        or unit(me, "is_in_combat") == true or unit(me, "is_casting_spell") == true
        or unit(me, "is_channelling_spell") == true or nav.movement_pending() or now < (encounter.supply_conjured or 0)
        or encounter.mid_meal(me) or encounter.mage_drinking(me)
        -- 0.61.0 (user: "falling behind the tank"): a 3 s conjure began whenever a follow walk paused
        or encounter.phase == "loot" or encounter.party_moving(now) or encounter.tank_beyond(me, decisions.FOLLOW_MAX_YD)
    local mana, maximum = unit(me, "get_power", 0), unit(me, "get_max_power", 0)
    local kind, id = encounter.supplies.plan({
        learned = function(spell_id) local s = safe(izi.spell, spell_id) return s ~= nil and safe(s.is_learned, s) == true end,
        count = function(item_id) local item = safe(izi.item, item_id) return item and safe(item.count, item) end,
    }, { now = now, busy = busy, no_gem = false, free_slots = safe(inventory.get_total_free_slots, inventory),
        mana = (type(mana) == "number" and type(maximum) == "number" and maximum > 0) and mana / maximum or 1 })
    if not kind then return end
    local spell = safe(izi.spell, id)
    if not eligible(spell, me, true) then return end
    if opt.casting.target(spell, id, me, "Conjuring " .. kind) then
        local duration = tonumber(safe(spell.cast_time_ms, spell)) or 0
        encounter.supply_conjured = now + math.max(encounter.supplies.GAP, duration / 1000 + 2)
        return "cast", "Conjuring " .. kind
    end
end

-- 0.49.0 (user 2026-12-06: "Ensure evocation casting is not interrupted"): while Evocation channels,
-- update() does nothing else - no walk (the pack died and the follow / loot walk began mid-channel), no
-- other cast, no phase work. Only the Mage engine's survival override (Ice Block at its health floor)
-- still runs, and nothing at all below EVOCATION_SAFE_HP health, where staying alive comes first.
encounter.EVOCATION_SAFE_HP = 0.25
function encounter.evocation_channel(me)
    if current_class ~= 8 or unit(me, "is_channelling_spell") ~= true then return false end
    local id = unit(me, "get_active_channel_spell_id")
    if type(id) ~= "number" or (id ~= encounter.EVOCATION_ID
        and safe(core.spell_book.get_spell_name, id) ~= "Evocation") then return false end
    return hp(me) > encounter.EVOCATION_SAFE_HP
end

function encounter.mage_evocation(me)
    if current_class ~= 8 or unit(me, "is_in_combat") ~= true then return nil end
    local max, current = unit(me, "get_max_power", 0), unit(me, "get_power", 0)
    if not max or max <= 0 or not current or current * 100 >= encounter.EVOCATION_BELOW_PCT * max then return nil end
    if unit(me, "is_channelling_spell") == true or unit(me, "is_casting_spell") == true then return "Channelling Evocation" end
    local gcd = unit(me, "gcd_remains")
    if type(gcd) == "number" and gcd > 0 then return nil end      -- only off the global cooldown
    -- 0.79.0 (Polestar Party mage.oom_plan): no Evocation channel while 2+ enemies are free on us, or one is in melee
    local evoc_ctx = encounter.mage_ctx(me, unit(me, "get_target"), safe(izi.enemies, 40) or {}, safe(core.time) or 0)
    local blocked, why = encounter.mage_rotation.evoc_blocked(evoc_ctx)
    if blocked then
        note("evoc_wait", "Evocation waits: " .. tostring(why) .. ".")
        return nil
    end
    local spell = safe(izi.spell, encounter.EVOCATION_ID)
    if not spell or not eligible(spell, me, true) or not opt.casting.target_ready(me, me, encounter.EVOCATION_ID) then return nil end
    if unit(me, "is_moving") ~= false or nav.movement_pending() then
        if not nav.release() then return "Stopping for Evocation" end
        if unit(me, "is_moving") ~= false then return "Stopping for Evocation" end
    end
    if opt.casting.target(spell, encounter.EVOCATION_ID, me, "Evocation") then return "Evocation" end
    return nil
end

-- 0.67.0 (audit T3): the area dispatcher walks a Mage INTO the pack for Arcane Explosion and nothing walked it back:
-- within STEP_OUT_AFTER_S of its last self-centred area cast, with an enemy within STEP_OUT_CLOSE_YD, it walks to a
-- spot STEP_OUT_YD from the pack's centre (our side first), safe and inside the tank's leash. While area casts still
-- go out the dispatcher acts first and this is not reached.
encounter.GROUND_CHANNEL_S = 10
encounter.STEP_OUT_YD, encounter.STEP_OUT_AFTER_S, encounter.STEP_OUT_CLOSE_YD = 10, 6, 6
-- 0.80.0 (user 2026-12-13: "do not run away from enemy packs when casting Frost Nova or Arcane Blast unless health is
-- below 30%"): the Mage's walks away from a pack after its own Frost Nova (mage_escape back-off, Nova Packs back-off)
-- or a self-centred Arcane cast (ae_step_out) happen only under MAGE_RETREAT_HP % health; above it the Mage stays.
encounter.MAGE_RETREAT_HP = 30
function encounter.mage_may_retreat(me)
    return alive(me) and hp(me) * 100 < encounter.MAGE_RETREAT_HP
end
function encounter.ae_step_out(leader, origin, pack, safe_point, now, key)
    local cast_at = aoe_dispatch.last_self_cast
    if not cast_at or now - cast_at > encounter.STEP_OUT_AFTER_S then return nil end
    local close, n, sx, sy, sz = false, 0, 0, 0, 0
    for _, enemy in ipairs(pack or {}) do
        local pos = alive(enemy) and unit(enemy, "get_position")
        if pos and distance(origin, pos) <= 12 * 12 then
            n, sx, sy, sz = n + 1, sx + pos.x, sy + pos.y, sz + pos.z
            if distance(origin, pos) <= encounter.STEP_OUT_CLOSE_YD ^ 2 then close = true end
        end
    end
    if not close then
        aoe_dispatch.last_self_cast = nil          -- out of reach already: done
        return nil
    end
    local c = { x = sx / n, y = sy / n, z = sz / n }
    local base = (origin.x == c.x and origin.y == c.y) and 0 or math.atan2(origin.y - c.y, origin.x - c.x)
    for _, turn in ipairs({ 0, 0.5, -0.5, 1, -1, 1.5, -1.5, math.pi }) do
        local a = base + turn
        local p = vec3.new(c.x + math.cos(a) * encounter.STEP_OUT_YD, c.y + math.sin(a) * encounter.STEP_OUT_YD, c.z)
        if safe_point(p.x, p.y, p.z) and (not leader or encounter.leashed_spot(leader, p.x, p.y, p.z)) then
            if nav.move(origin, p, safe_point, now, key, core.time, world) then return "Stepping out of the pack" end
            return nil
        end
    end
    return nil
end
function encounter.mage_escape(me, leader, origin, safe_point, now, key, threats, maximum)
    if current_class ~= 8 or encounter.phase ~= "combat" or nav.impaired() then return nil end
    local guid = unit(me, "get_guid")
    local nearest, nearest_d2
    for _, row in ipairs(threats or {}) do
        local pos = unit(row.unit, "get_position")
        if row.victim == guid and alive(row.unit) and pos then
            local d2 = distance(origin, pos)
            if d2 <= encounter.NOVA_YD ^ 2 and (not nearest_d2 or d2 < nearest_d2) then nearest, nearest_d2 = row.unit, d2 end
        end
    end
    local held = encounter.nova
    if held and now >= held.until_at then held = nil encounter.nova = nil end
    -- 0.79.0 (Polestar Party ice_lance.lua rule 6): a Fingers of Frost charge goes into Ice Lance before Frost Nova,
    -- unless kiting a melee enemy
    local waits = nearest and not held and encounter.mage_rotation.nova_waits(encounter.mage_ctx(me, unit(me, "get_target"), encounter.rows_units(threats), now))
    if not held and nearest and not waits then
        for _, other in ipairs(safe(izi.enemies, 10) or {}) do
            if encounter.controlled(other) then return nil end       -- Nova's damage breaks it
        end
        for _, id in ipairs(encounter.NOVA_IDS) do
            local spell = safe(izi.spell, id)
            if spell and eligible(spell, me, true) and opt.casting.target(spell, id, me, "Frost Nova") then
                encounter.nova = { guid = unit(nearest, "get_guid"), until_at = now + encounter.NOVA_BACKOFF_S }
                return "Frost Nova"
            end
        end
        return nil
    end
    if held and not encounter.mage_may_retreat(me) then return nil end    -- 0.80.0: no back-off above 30 % health
    if held then
        -- the rooted enemy: step out of its reach, then cast from there
        for _, row in ipairs(threats or {}) do
            if unit(row.unit, "get_guid") == held.guid and alive(row.unit) then
                if encounter.position(me, row.unit, leader, origin, safe_point, now, key,
                    encounter.NOVA_CLEAR_YD, math.max(encounter.NOVA_CLEAR_YD + 4, maximum or 0)) then
                    return "Backing away from " .. (unit(row.unit, "get_name") or "the enemy")
                end
                return nil
            end
        end
    end
    return nil
end

-- During combat only loot what is in reach, after combat/healing actions. Never
-- navigate to a corpse or stop a cast to loot while the tank is fighting.
-- 0.10.15 (user: "Loot enemy targets even in combat whenever enemy corpse is in range and
-- can be looted"): it needed us standing still with no walk of ours, which a melee in a
-- fight almost never is. Now a lootable corpse within COMBAT_LOOT_YD is looted at once: a
-- walk of ours is stopped first and seen to stop (the interact may turn us; AGENTS.md
-- section 5), and the walk is aimed again on the next tick. A corpse that will not loot is
-- left after COMBAT_LOOT_TRIES tries, so it cannot keep stopping our walks.
encounter.COMBAT_LOOT_YD, encounter.COMBAT_LOOT_TRIES = 5, 3
local combat_loot_tries, combat_loot_map = {}, nil
function encounter.nearby_loot(me, origin, now)
    if combat_loot_map ~= loot_map then combat_loot_tries, combat_loot_map = {}, loot_map end
    if not opt.loot:get_state() or now < next_corpse_scan or unit(me,"is_mounted") ~= false
        or unit(me,"is_casting_spell") == true or unit(me,"is_channelling_spell") == true then return end
    next_corpse_scan = now + 0.3
    local found, guid
    for _, object in ipairs(safe(core.object_manager.get_all_objects) or {}) do
        local pos = unit(object,"get_position")
        local id = unit(object,"get_guid")
        if id and pos and distance(origin,pos) <= encounter.COMBAT_LOOT_YD^2 and unit(object,"is_dead_or_ghost") == true
            and unit(object,"can_be_looted") == true and now >= (skipped_corpses[id] or 0) then
            found, guid = object, id
            break
        end
    end
    if not found then return end
    local released = false
    if nav.owns_movement() then
        if not nav.release() then return end     -- our walk did not stop: no interact now
        released = true
    end
    if unit(me,"is_moving") ~= false then
        -- still sliding to a stop after our walk: loot on the next scan; someone else moving us: leave it
        if released then next_corpse_scan = now + 0.1 return true end
        return
    end
    local tries = (combat_loot_tries[guid] or 0) + 1
    combat_loot_tries[guid] = tries
    skipped_corpses[guid] = now + (tries >= encounter.COMBAT_LOOT_TRIES and 30 or 3)
    -- 0.11.0: an accepted request loots it; a roll item left on it is not looted again
    if safe(core.input.loot_object,found,true) == true then skipped_corpses[guid] = encounter.LOOTED end
    return true
end

-- What the status panel and the pop-up show about the party (update tick).
local view = { leader = nil, leader_d2 = nil, target = nil, target_hp = nil, role = nil }

-- Kept out of update(): Lua 5.1 allows a function 60 upvalues, and the
-- encoded release wraps the file in one more function.
local function refresh_lists(me, now, which)
    if which == "travel" then
        if tab ~= "party" and tab ~= "travel" then return end
        local level, race = unit(me, "get_level"), unit(me, "get_race_id")
        if level ~= dungeon_level or race ~= travel_race then
            travel_race = race
            dungeon_travel.set_race(race)          -- 0.6.6: no dungeon inside an enemy capital
            dungeon_level, dungeon_rows = level, dungeon_travel.for_level(level, all_dungeons)
        end
        return
    end
    if tab ~= "party" or now < roster_at then return end
    roster_at = now + 1
    local names, roles = {}, {}
    local labels = { TANK = "Tank", HEALER = "Healer", DAMAGER = "Damage", [0] = "Tank", [1] = "Healer", [2] = "Damage" }
    for _, member in ipairs(safe(core.object_manager.get_party_members) or {}) do
        local name = member.name
        if type(name) == "string" and name ~= "" then
            names[#names + 1] = name
            roles[name] = labels[member.role] or labels[unit(member.object, "get_group_role")] or "No role"
        end
    end
    opt.roster_roles = roles
    table.sort(names)
    roster_names = names
end

-- Standing in a hazard: step onto the leader's trail, else the nearest safe spot AXIOM
-- says can be walked to (nav.escape_spot, check_spots, 0.10.17), else - only when that
-- query could not be sent or found nothing - 5 yd to a safe side.
local function escape_danger(leader, origin, danger, safe_point, now, key)
    local fallback = field.follow_point(leader, origin, 0, 0, safe_point, now)
    local checked
    if not fallback then
        local spot, why = nav.escape_spot(origin, safe_point, now, key)
        if spot then fallback = vec3.new(spot.x, spot.y, spot.z)
        elseif why == "pending" then checked = true end
    end
    if not fallback and not checked then
        for step = 0, 7 do
            local theta = step * math.pi / 4
            local x, y = origin.x + 5 * math.cos(theta), origin.y + 5 * math.sin(theta)
            if safe_point(x, y, origin.z) then
                fallback = vec3.new(x, y, origin.z)
                break
            end
        end
    end
    local escape_safe = field.make_safe(danger, origin, true)
    if not fallback and not checked then note("escape", "standing in an unsafe area and no safe point was found") end
    if nav.audit(escape_safe) and fallback then
        nav.move(origin,fallback,escape_safe,now,key,core.time,world)
    end
end

-- 0.69.0 (user: "keep player position away from the enemy mob by 15 yards"): inside KEEP_YD of an enemy with
-- Whirlwind (aura 8989, encounter.whirlwind) - walk (AXIOM, nav.move) to a safe spot KEEP_YD + 2 yd from it. The walk
-- may start inside the circle (the escape check), its goal may not. The status line while walking out, else false.
function encounter.keep_from_whirlwind(origin, danger, now, key)
    local whirlwind = require("whirlwind")      -- not a main-chunk local: main.lua is at its local limit
    local spots = encounter.whirlwind
    if not spots or #spots == 0 or not whirlwind.inside(origin, spots) then return false end
    local spot = whirlwind.away_spot(origin, spots, field.make_safe(danger, origin, false))
    if not spot then
        note("whirlwind", "within " .. whirlwind.KEEP_YD .. " yd of a Whirlwind and no safe spot outside it was found")
        return false
    end
    local escape_safe = field.make_safe(danger, origin, true)
    if nav.audit(escape_safe) then
        nav.move(origin, vec3.new(spot.x, spot.y, spot.z), escape_safe, now, key, core.time, world)
    end
    return "Keeping " .. whirlwind.KEEP_YD .. " yd from a Whirlwind"
end

--- 0.69.0: lists the enemies with Whirlwind (encounter.whirlwind) and returns `base` refusing ground within 15 yd of them.
--- (Helpers outside update(): its upvalues are at the structure test's limit.)
function encounter.whirlwind_safe(hostiles, base)
    local whirlwind = require("whirlwind")
    encounter.whirlwind = whirlwind.spinning(hostiles, unit)
    return whirlwind.guard(base, encounter.whirlwind)
end

--- 0.69.0: the target has Whirlwind (aura 8989): casts at it pause.
function encounter.whirlwind_on(target)
    return require("whirlwind").has(target, unit)
end

-- The Limits tab's resource floors, and a healer's mana reserve for healing.
local function damage_allowed(me, role, target, wand)
    for _, resource in ipairs(resource_limits) do
        local minimum = resource[3]:get()
        if minimum > 0 and not (wand and resource[1] == "MANA") then
            local max = unit(me, "get_max_power", resource[2])
            local current = unit(me, "get_power", resource[2])
            if max and max > 0 and current and current * 100 < minimum * max then return false end
        end
    end
    if not wand and role == "healer" and opt.healer_mana:get() > 0 then
        local max, current = unit(me, "get_max_power", 0), unit(me, "get_power", 0)
        if max and max > 0 and current and current * 100 < opt.healer_mana:get() * max then return false end
    end
    -- audit I2: about to pull the mob off the tank - let the tank's threat build
    if target and decisions.threat_hold(unit(me, "get_threat_situation", target),
        unit(unit(target, "get_target"), "get_guid") == unit(me, "get_guid")) then
        -- 0.78.0 (user 2026-12-12: "when class is DPS then always deal damage"): a DPS role keeps attacking; a wand
        -- class (Mage / Priest / Warlock) uses its wand (little threat) until the tank is ahead again
        if role == "ranged" or role == "melee" or role == "hybrid" then
            if current_class == 8 or current_class == 5 or current_class == 9 then opt.casting.threat_wand = true end
            note("threat", "Close to pulling the target off the tank - DPS keeps dealing damage (wand if any).")
            return true
        end
        note("threat", "Holding damage: close to pulling the target off the tank.")
        return false
    end
    return true
end

function encounter.wand(me, target, leader, origin, now, key, safe_point, role, pack)
    opt.casting.priest_wand = opt.priest_wand:get_state() == true
    -- 0.33.0: the wand goes to the lowest-health enemy in wand range (not one that is crowd controlled)
    if target and #(pack or {}) > 1 and opt.casting.wand_mana(me) then
        target = encounter.wand_pick.pick(target, pack, {
            ok = function(u) return alive(u) and unit(me, "can_attack", u) == true and not encounter.controlled(u)
                and (unit(me, "distance_to", u) or 99) <= 30 end,      -- 0.67.0: IZI distance_to (no get_distance)
            hp = hp,
            same = function(a, b) return unit(a, "get_guid") == unit(b, "get_guid") end })
    end
    -- mana is back above the wand band: stop the wand we started (the real spells take over again)
    if not opt.casting.wand_mana(me) then safe(opt.casting.wand_stop) end
    if not target or not opt.casting.wand_mana(me) or not damage_allowed(me, role, target, true)
        or encounter.controlled(target) or not encounter.within_party_range(leader, origin) then return end
    local spell = safe(izi.spell, 5019)
    if not spell or safe(spell.is_learned, spell) ~= true or safe(spell.is_usable, spell) ~= true or not opt.casting.wand_equipped() then return end
    if opt.casting.wand_active(target) then return "Shooting wand" end
    if cast({5019}, target, me, now) then return "Using wand" end
    local range = safe(core.spell_book.get_spell_range_data, 5019)
    local guid, pos = unit(target, "get_guid"), unit(target, "get_position")
    if range and type(range.max) == "number" and range.max > 0 and pos and guid then
        if encounter.position(me, target, leader, origin, safe_point, now, key, range.min or 0, range.max) then
            return "Moving into wand range"
        end
        if nav.sight(origin, pos, guid, now, key, safe_point, core.time, world,
            function() if alive(target) and unit(target, "get_guid") == guid then return unit(target, "get_position") end end,
            function() return unit(me, "get_position") end, range.max, range.min or 0) then return "Moving for wand line of sight" end
    end
end

--- 0.6.7: attacked during a trip. The trip is held and this character fights what attacks
--- it (the "Fight back when attacked" box), then the trip resumes. True while it does.
function encounter.travel_defend(me, now)
    if not opt.fight_outside:get_state() or unit(me, "is_in_combat") ~= true or unit(me, "is_on_taxi") == true then
        return false
    end
    -- (0.18.0: also while following outdoors, with no trip to hold)
    if dungeon_travel.active() and not dungeon_travel.hold("Attacked - fighting back") then return false end
    if unit(me, "is_mounted") == true then
        safe(core.input and core.input.dismount)
        return true
    end
    if unit(me, "is_casting_spell") == true or unit(me, "is_channelling_spell") == true then return true end
    refresh_rotation(me, now)
    local origin = unit(me, "get_position")
    local role = profiles.select(current_class, current_spec)
    if not origin then return true end
    local guid = unit(me, "get_guid")
    local ids = guid and { [guid] = true } or {}
    local danger, _, pack, attackers, threats = field.observe_enemies(ids, origin, nil, guid)
    local target, best
    for _, row in ipairs(threats) do
        local enemy = row.unit
        local pos = unit(enemy, "get_position")
        if row.victim and pos and unit(me, "can_attack", enemy) == true
            and not encounter.controlled(enemy) and not decisions.blocked(enemy) then
            local d2 = distance(origin, pos)
            if not best or d2 < best then target, best = enemy, d2 end
        end
    end
    local members = { me }
    if encounter.defend(me, now) then return true end
    if role and encounter.heal(me, members, role, now) then return true end
    if encounter.mana_agate(me, now) then return true end
    if not target or not role then return true end
    encounter.sync_target(me, target)
    if encounter.face(me, target, 40) then return true end
    local melee = role == "melee" or role == "hybrid"
    local safe_point = field.make_safe(danger, origin, false)
    if encounter.wand(me, target, me, origin, now, world(), safe_point, role, pack) then return true end
    if melee and not encounter.in_melee(me, target, origin) then
        chase_melee(me, target, me, origin, safe_point, now, world(), false, false)
        return true
    end
    if encounter.preferred() then
        if melee and cast(rotation(current_key, "meleesingle", defaults, dps_rotation), target, me, now) then
            melee_attack(me, target, now)
            return true
        end
        if best <= 900 then cast(rotation(current_key, "rangedsingle", defaults, not melee and dps_rotation or nil), target, me, now) end
        if melee then melee_attack(me, target, now) end
    else
        encounter.auto_rotate(me, target, origin, now, melee, pack, attackers)
    end
    return true
end

-- ============================================================================
-- 0.71.0 SESSION LOG EVENTS AND MAGE AREA SPELLS (session_log.lua format v2, mage_aoe.lua)
-- (user 2026-12-12: "use better logging for debugging, format to get the best claude ai results"; "Rank 1 Blizzard
-- and Arcane Explosion ... DO NOT waste mana by casting a partial blizzard spell")
encounter.LOG_STATE_S, encounter.LOG_STATE_IDLE_S, encounter.LOG_WAIT_S = 2, 10, 5
encounter.log_throttle = {}
--- one structured event (session_log.event); spell ids get their name and Mage rank; aoe.wait (decided every tick)
--- is written when its reason changes or every LOG_WAIT_S
-- 0.83.0 (follow audit M9): AXIOM walk events of our walks go to the session log as nav.<event> lines (nav.on_event is
-- pointed here beside encounter.supplies)
function encounter.nav_event(name, info)
    local me = safe(izi.me)
    local here, tank = me and unit(me, "get_position"), encounter.tank_pos()
    local function yd(a, b) return (a and b) and math.floor(math.sqrt(distance(a, b)) * 10 + 0.5) / 10 or nil end
    encounter.log_event("nav." .. name, { kind = info.kind, retarget = info.retarget,
        pos = here and string.format("(%.1f,%.1f,%.1f)", here.x, here.y, here.z) or nil,
        goal_yd = yd(here, info.goal), tank_yd = yd(here, tank) })
end
function encounter.log_event(name, fields, level)
    fields = type(fields) == "table" and fields or {}
    if name == "aoe.wait" then
        local key = tostring(fields.spell) .. ":" .. tostring(fields.reason)
        local t = safe(core.time) or 0
        local last = encounter.log_throttle[name]
        if last and last.key == key and t - last.at < encounter.LOG_WAIT_S then return end
        encounter.log_throttle[name] = { key = key, at = t }
    end
    if fields.spell then
        fields.name = fields.name or safe(core.spell_book.get_spell_name, fields.spell)
        local _, rank = encounter.mage_aoe.family_of(fields.spell)
        if rank then fields.rank = rank end
    end
    safe(opt.log.event, name, fields, level)
end
--- mana in percent (power type 0), nil when unreadable
function encounter.mana_pct(me)
    local maximum, current = unit(me, "get_max_power", 0), unit(me, "get_power", 0)
    if type(maximum) ~= "number" or maximum <= 0 or type(current) ~= "number" then return nil end
    return math.floor(current * 100 / maximum + 0.5)
end
--- the rank aoe_dispatch casts for a listed area spell: a Mage's Rank 1 Blizzard / Arcane Explosion (Spells tab box)
-- 0.75.0: the rank comes from mage_ranks.pick (mana budget for the fight, kill shot, never below half the ranks)
-- instead of always Rank 1 - the 19:45 log had 71 Rank 1 Arcane Explosions, most of the area damage lost
function encounter.aoe_rank(id)
    if current_class ~= 8 or opt.mage_aoe_rank1:get_state() ~= true then return id end
    local family = encounter.mage_aoe.family_of(id)
    if not family then return id end
    local learned = {}
    for _, rank_id in ipairs(encounter.mage_aoe.FAMILIES[family]) do
        local spell = safe(izi.spell, rank_id)
        if spell ~= nil and safe(spell.is_learned, spell) == true then learned[#learned + 1] = rank_id end
    end
    if #learned == 0 then return id end
    local ctx = encounter.ranks.ctx or {}
    return encounter.rank_choice(learned, math.max(2, math.min(ctx.pack_n or 2, 6)), family) or id
end
encounter.rank_cache, encounter.rank_logged = {}, {}
--- tooltip damage / mana cost of a rank, read once per 30 s (spell power and talents change slowly)
function encounter.rank_figure(kind, id)
    local now = safe(core.time) or 0
    local key = kind .. id
    local row = encounter.rank_cache[key]
    if row and now - row.at < 30 then return row.value end
    local value
    if kind == "damage" then
        local helper = safe(require, "common/utility/spell_helper")
        value = helper and safe(helper.get_spell_damage, helper, id) or nil
    else
        value = 0
        for _, entry in ipairs(safe(core.spell_book.get_spell_costs, id) or {}) do
            if entry.cost_type == 0 then value = value + (entry.cost or 0) end
        end
    end
    encounter.rank_cache[key] = { at = now, value = value }
    return value
end
--- pick a rank and write a rank.pick line when a spell's chosen rank or reason changes
function encounter.rank_choice(ids, hits, name)
    local id, why = encounter.ranks.pick(ids, hits)
    if id then
        local key = tostring(name or ids[1])
        local mark = tostring(id) .. why
        if encounter.rank_logged[key] ~= mark then
            encounter.rank_logged[key] = mark
            local at = 0
            for i, rank_id in ipairs(ids) do if rank_id == id then at = i end end
            local ctx = encounter.ranks.ctx or {}
            encounter.log_event("rank.pick", { spell = id, of = #ids, rank_at = at, reason = why, hits = hits,
                mp = encounter.mana_pct(encounter.rank_me), pack_hp = ctx.pack_hp, target_hp = ctx.target_hp })
        end
    end
    return id
end
--- every tick: what the rank picker reads (mage_ranks.update)
function encounter.rank_update(me, target, pack)
    local on = current_class == 8 and opt.mage_aoe_rank1:get_state() == true
    encounter.rank_me = me
    if not on then return encounter.ranks.update(false, nil) end
    local pack_hp, n = 0, 0
    for _, enemy in ipairs(pack or {}) do
        local h = alive(enemy) and unit(enemy, "get_health")
        if type(h) == "number" and h > 0 then pack_hp, n = pack_hp + h, n + 1 end
    end
    local target_hp = alive(target) and unit(target, "get_health") or nil
    if n == 0 and type(target_hp) == "number" then pack_hp, n = target_hp, 1 end
    encounter.ranks.update(true, { mana = unit(me, "get_power", 0), mana_max = unit(me, "get_max_power", 0),
        pack_hp = pack_hp, pack_n = n, target_hp = target_hp,
        damage = function(id) return encounter.rank_figure("damage", id) end,
        cost = function(id) return encounter.rank_figure("cost", id) end })
end
function encounter.rank_pick(ids, name) return encounter.rank_choice(ids, 1, name) end
--- the engine's copies of the area spells aoe_dispatch owns (quest_rotation.set_owned_area)
function encounter.owned_area()
    if current_class ~= 8 or opt.mage_aoe_rank1:get_state() ~= true then return {} end
    return { [encounter.mage_aoe.NAMES.blizzard] = true, [encounter.mage_aoe.NAMES.arcane_explosion] = true }
end
--- may a ground spell start now? Only Blizzard is gated (mage_aoe.blizzard_gate: it must channel to the end)
function encounter.ground_gate(me, tank, origin, pack, id, center, radius, minimum)
    if encounter.mage_aoe.family_of(id) ~= "blizzard" then return true end
    local me_id = unit(me, "get_guid")
    local near, covered = 0, {}
    local escape2 = encounter.mage_aoe.ESCAPE_YD ^ 2
    for _, enemy in ipairs(pack or {}) do
        local p = unit(enemy, "get_position")
        if p and alive(enemy) then
            if unit(unit(enemy, "get_target"), "get_guid") == me_id and distance(origin, p) <= escape2 then near = near + 1 end
            if (p.x - center.x) ^ 2 + (p.y - center.y) ^ 2 <= radius ^ 2 and math.abs(p.z - center.z) <= radius + 1 then
                covered[#covered + 1] = hp(enemy)
            end
        end
    end
    local tank_id = unit(tank, "get_guid")
    local tank_pos = unit(tank, "get_position")
    local leash_ok = tank_id == nil or tank_id == me_id or not tank_pos
        or distance(origin, tank_pos) <= encounter.COMBAT_LEASH_YD ^ 2
    return encounter.mage_aoe.blizzard_gate({
        tank_moving = tank_id ~= me_id and unit(tank, "is_moving") == true,
        attackers_near = near, leash_ok = leash_ok, radius = radius, min_hits = minimum, covered_hp = covered,
        center_yd = math.sqrt((origin.x - center.x) ^ 2 + (origin.y - center.y) ^ 2),
    })
end
function encounter.blizzard_started(me, id, hits, now)
    if encounter.mage_aoe.family_of(id) ~= "blizzard" then return end
    encounter.mage_aoe.started(id, now, hits, encounter.mana_pct(me))
end
--- every tick: a Blizzard of ours that ended is logged as full or partial (with the reason)
function encounter.blizzard_tick(me, now)
    local channelling = unit(me, "is_channelling_spell") == true
    local ended = encounter.mage_aoe.tick(now, channelling, channelling and unit(me, "get_active_channel_spell_id") or nil)
    if not ended then return end
    if ended.never then
        return encounter.log_event("blizzard.never", { spell = ended.id, hits = ended.hits, reason = ended.reason }, "WARN")
    end
    encounter.log_event(ended.full and "blizzard.full" or "blizzard.partial", { spell = ended.id,
        elapsed_s = ended.elapsed, hits = ended.hits, reason = ended.reason, mana_start = ended.mana_pct,
        mana_now = encounter.mana_pct(me) }, ended.full and "INFO" or "WARN")
end
--- who and where: at the first instance tick and on every map change
function encounter.log_context(me, key)
    safe(opt.log.context, { version = encounter.version, class = current_class, spec = current_spec,
        level = unit(me, "get_level"), map = key, instance = safe(core.get_instance_type),
        role = profiles.select(current_class, current_spec), rank1_aoe = opt.mage_aoe_rank1:get_state() == true,
        leash_yd = encounter.COMBAT_LEASH_YD })
end
--- a GUID's last 6 characters: enough to tell two enemies of the same name apart in the log
function encounter.short_guid(u)
    local guid = unit(u, "get_guid")
    return guid and tostring(guid):sub(-6) or nil
end
--- kick.sent: the interrupt that went out, at whom, how late, and whether we owned the cast (party_tactics)
function encounter.log_kick(id, enemy, row)
    encounter.log_event("kick.sent", { spell = id, caster = unit(enemy, "get_name"), caster_id = encounter.short_guid(enemy),
        ms_left = row.remaining, danger = row.danger, share = row.share,
        enemy_spell = unit(enemy, row.channel and "get_active_channel_spell_id" or "get_active_spell_id") })
end
--- target.switch when the attacked enemy changes
function encounter.log_target(target)
    local guid = unit(target, "get_guid")
    if guid == encounter.logged_target then return end
    encounter.logged_target = guid
    if not guid then return end
    encounter.log_event("target.switch", { target = unit(target, "get_name"), id = encounter.short_guid(target),
        hp = math.floor(hp(target) * 100 + 0.5), marked = unit(target, "get_target_marker_index"),
        fleeing = encounter.fleeing(target) or nil, focus_kept = (encounter.focus_guid == guid) or nil })
end
--- STATE snapshot: every LOG_STATE_S in a fight, LOG_STATE_IDLE_S otherwise
function encounter.log_state(me, now, s)
    local gap = s.fight and encounter.LOG_STATE_S or encounter.LOG_STATE_IDLE_S
    if encounter.state_at and now >= encounter.state_at and now - encounter.state_at < gap then return end
    encounter.state_at = now
    local origin, tpos, lpos = s.origin, unit(s.target, "get_position"), unit(s.leader, "get_position")
    safe(opt.log.state, {
        hp = math.floor(hp(me) * 100 + 0.5), mp = encounter.mana_pct(me), role = s.role, phase = encounter.phase or "idle",
        target = unit(s.target, "get_name"), target_id = encounter.short_guid(s.target),
        target_hp = s.target and math.floor(hp(s.target) * 100 + 0.5) or nil,
        target_yd = (origin and tpos) and math.floor(math.sqrt(distance(origin, tpos)) * 10 + 0.5) / 10 or nil,
        pack = #(s.pack or {}), tank = unit(s.leader, "get_name"),
        tank_yd = (origin and lpos) and math.floor(math.sqrt(distance(origin, lpos)) * 10 + 0.5) / 10 or nil,
        moving = unit(me, "is_moving") == true, combat = unit(me, "is_in_combat") == true,
        casting = unit(me, "get_active_spell_id") or (unit(me, "is_channelling_spell") == true and "channel" or nil),
        walk = nav.owns_movement() and "ours" or (nav.movement_pending() and "pending" or "none"),
        act = activity.kind, pos = origin })
end

local function update()
    local now = core.time()
    encounter.nova_pack.watch(now, encounter.nova_back_stop)    -- 0.56.0: the backward key never outlives the pass
    if now < next_tick then return end
    next_tick = now + 0.08          -- 0.46.0 (user: react more quickly): was 0.15 (0.9.7)
    encounter.COMBAT_LEASH_YD = tonumber(opt.combat_leash:get()) or encounter.COMBAT_LEASH_YD   -- 0.67.0: Spells tab
    local running = enabled:get_state() and not paused
    local traveling = dungeon_travel.active()
    -- 0.13.0: a Navigation tab trip is the user's own; Start or a dungeon trip ends it
    local own_trip = encounter.destinations.active()
    if own_trip and (running or traveling) then encounter.destinations.cancel() own_trip = false end
    if not running and not traveling then
        if (shutting_down or active_world or nav.trip_active()) and not own_trip then
            shutting_down = not nav.release()
        end
        if active_world then field.reset_trails() active_world = nil end
        view.leader, view.leader_d2, view.target, view.target_hp = nil, nil, nil, nil
        if enabled:get_state() then act("paused", "Paused") else act("idle", "Stopped") end
        if tab == "general" or tab == "resting" then return end
    end
    if running or traveling then nav.refresh_client() end
    local me = safe(izi.me)
    -- 0.28.0 (user: "Add Corpse run"): a death outdoors runs back to the corpse; it goes on even after the
    -- trip that was walking was stopped, and the interrupted entrance trip restarts once alive again
    if me and opt.corpse_run:get_state() and not paused and not own_trip and (running or traveling or encounter.corpse.active()) then
        local status, resumed = encounter.corpse_run(me, tostring(safe(core.get_instance_type) or ""):lower())
        if status then
            if dungeon_travel.active() then dungeon_travel.suspend_for_death("Travel stopped: corpse run.") end
            return act("dead", status)
        elseif resumed then
            dungeon_travel.resume_after_death()
        end
    elseif paused and encounter.corpse.active() then
        encounter.corpse.reset()
    end
    refresh_lists(me, now, "travel")
    do local st = opt.swing() if st then safe(st.tick, me) end end      -- the swing timer's "us"
    local instance = tostring(safe(core.get_instance_type) or ""):lower()
    -- 0.12.0: a stun, root, fear... pauses every walk of ours (nav.set_impaired)
    local impaired = encounter.track_impairment(me)
    if running and not impaired and unit(me, "is_in_combat") == false then
        local action, label = encounter.mana_agate(me, now, instance == "party" or instance == "raid")
        if action then return act(action, label) end
        local scroll = encounter.scrolls_tick(me, now)                   -- 0.79.0
        if scroll then return act("item", scroll) end
    end
    if traveling then
        if running then encounter.outdoor.observe() end
        act("travel", dungeon_travel.status ~= "" and dungeon_travel.status or "Traveling")
        if me and not alive(me) then dungeon_travel.cancel("Travel stopped: character unavailable.")
        elseif paused then
            -- 0.6.7: Pause holds the trip (it used to send the walk again on the next tick)
            if dungeon_travel.hold("Travel paused") then nav.release() end
        elseif impaired then
            -- the trip is held (its walk was stopped once); the next free tick resumes it
            dungeon_travel.hold("Travel paused: cannot move (" .. impaired .. ")")
        elseif me and encounter.shield(me, now) then act("buff", "Lightning Shield")
        elseif me and not opt.flee:get_state() and encounter.travel_defend(me, now) then
            act("combat", dungeon_travel.status)
        elseif me then
            -- 0.28.0: fleeing never pauses the trip for a fight (and never fights back)
            local fleeing = opt.flee:get_state()
            if fleeing then encounter.flee(me, now) end
            dungeon_travel.avoid_players = opt.avoid_players:get_state() == true
            dungeon_travel.tick(now, safe(dungeon_travel.continent) or safe(core.get_map_id), instance,
                unit(me, "is_in_combat") == true and not fleeing,
                unit(me, "is_on_taxi") == true, me)
        end
        return
    end
    local in_instance = instance == "party" or instance == "raid"
    -- 0.64.0: the Spells tab's Mage-only rows (Nova Packs, Set Talents) follow the class too
    if tab == "spells" or (running and in_instance) then          -- 0.65.0: the Combat tab is the Spells tab's views
        refresh_rotation(me, now)
    end
    local members, ids, assigned_tank
    if running and (in_instance or transfer:get_state()) and alive(me) then
        members, ids, assigned_tank = field.party(me, instance == "raid")
    end
    refresh_lists(me, now, "roster")
    if not running then return end
    if encounter.evocation_channel(me) then                          -- 0.49.0: never interrupt Evocation
        return act("cast", "Channelling Evocation")
    end
    local dying = encounter.death_run(me, instance)
    if dying then return act("dead", dying) end
    if encounter.shield(me, now) then return act("buff", "Lightning Shield") end
    -- 0.18.0: outside a dungeon, follow the set player (outdoor.lua)
    if not in_instance and alive(me) then
        local doing = encounter.outdoor.tick(me, now)
        if doing then
            if active_world then field.reset_trails() active_world = nil end
            nav.set_policy(false)
            return act("follow", doing)
        end
    end
    if not in_instance and not transfer:get_state() then
        if active_world or shutting_down then
            shutting_down = not nav.release()
            field.reset_trails() active_world = nil
        end
        nav.set_policy(false)
        return act("wait", "Waiting to enter a dungeon")
    end
    -- dead: prompts.lua accepts a resurrection, or takes a soulstone / Reincarnation
    -- offer once the party is out of combat (answer_prompts, update tick)
    if not alive(me) then nav.release() return act("dead", "Dead - waiting for a resurrection") end
    -- 0.65.0: Escape Artist breaks a root / stun at once, whatever else this tick does
    if type(encounter.rotation.escape) == "function" and encounter.rotation.escape(me, racial_enabled:get_state()) then
        return act("racial", "Escape Artist")
    end
    local origin = unit(me, "get_position")
    if not origin then nav.release() return end
    encounter.blizzard_tick(me, now)               -- 0.71.0: each Blizzard of ours logged to its end (full / partial)
    -- 0.10.17: dungeon walks hop obstacles, take drops by health and bend round idle mobs
    local max_health = unit(me, "get_max_health")
    nav.set_policy(in_instance, max_health and max_health > 0 and hp(me) or nil, unit(me, "is_in_combat") == true)
    if nav.trip_active() then
        if not transfer:get_state() or unit(me,"is_in_combat") ~= false then nav.release() end
        return act("travel", "Traveling to the dungeon")
    end
    local key = world()
    if key ~= active_world then
        nav.release()
        field.reset_trails() active_world = key
        nav.forget()                               -- 0.14.0: failures were for the old map
        nav.forget_lines()                         -- 0.64.0: wall verdicts were for the old map
        encounter.focus_unit = nil
        encounter.phase, encounter.pull_target, encounter.fallback_guid = nil, nil, nil
        encounter.runner, encounter.flee_sample = nil, nil
        encounter.last_tank = nil
        encounter.dps_follow.reset()               -- 0.86.0: kinds seen and the DPS followed belong to the old map
        opt.buff_tries = {}                        -- 0.88.0
        encounter.rest_latched, encounter.opener, encounter.recall_until = false, nil, nil
        encounter.poly.reset()                     -- 0.67.0: a sheep of the old map is gone
        encounter.mage_aoe.reset()                 -- 0.71.0: a channel of the old map is over
        encounter.log_context(me, key)             -- 0.71.0: the session log says where we are
    end
    local flying = unit(me, "is_on_taxi")
    if flying then return act("travel", "On a flight") end
    if not members then nav.release() return act("wait", "No party members found") end
    local follow_tank = opt.follow_tank:get_state() == true
    local leader, injured, named, tank_guess = field.priorities(members, origin, in_instance, follow_tank)
    -- 0.86.0 (user 2026-12-14: "follow a DPS, If your class is a casting class then follow a casting DPS, if class is
    -- a melee class then follow a melee DPS"): a Follow Priority name still wins; no matching DPS = the tank as before
    local dps = not named and encounter.dps_leader(me, members, origin) or nil
    if dps then leader = dps end
    encounter.following_dps = dps
    if in_instance or (follow_tank and assigned_tank) then
        leader = encounter.track_tank(leader, not named and not dps and assigned_tank or nil, now)
    end
    -- The enemy is always the TANK's target (the assigned tank, else the tank
    -- guess), even while a follow-priority name is being followed.
    local tank = (assigned_tank and assigned_tank.unit) or tank_guess or leader
    encounter.current_tank = tank
    encounter.member_ids = ids                     -- 0.12.0: who the interrupt scan protects
    encounter.member_units = members               -- 0.70.0: who shares the kicks (party_tactics.kickers)
    -- 0.48.0: did the last area spell pull one of the tank's enemies onto us? (cast_tuning.lua)
    if encounter.tuning.observe(now, function(u) return unit(unit(u, "get_target"), "get_guid") end,
        unit(me, "get_guid")) == "strike" then
        local values, status = encounter.tune_summary()
        note("tuning", "An area spell pulled aggro. " .. tostring(status) .. " " .. tostring(values) .. ".")
    end
    local target = encounter.assist(me, tank, now, ids)
    -- 0.87.0 (user 2026-12-14: "When the party member being followed enters combat then move player as needed to be in
    -- range of the spell to be cast"): no tank target, and the DPS we follow is fighting -> its (engaged) target. The
    -- usual range walk below (encounter.position: spell range, cast-view refusals) then brings us into range.
    if not target and encounter.following_dps then target = encounter.followed_fight(me, encounter.following_dps) end
    local danger, caster, pack, attackers, threats, hostiles = field.observe_enemies(
        ids, origin, unit(encounter.focus_unit, "get_guid") or unit(target, "get_guid"), unit(me, "get_guid"))
    encounter.last_pack = pack                     -- 0.48.0: the Mage engine's area casts are learned from too
    if encounter.protect_control(me, target) then target = nil end
    -- Fight back: with no leader target, pick the party's most urgent enemy
    -- (the one hitting this character, a healer, then anyone but the tank).
    local leader_fighting = unit(tank,"is_in_combat") == true or unit(leader,"is_in_combat") == true
    local self_fighting = opt.defend:get_state() and unit(me,"is_in_combat") == true
    -- 0.6.7: any party member fighting nearby is the party's fight
    local party_fighting = leader_fighting or encounter.party_fighting(members, origin)
    if not target and (party_fighting or self_fighting) then
        local rows, healers = {}, {}
        for _, ally in ipairs(members) do
            local guid = unit(ally, "get_guid")
            if guid and (unit(ally, "get_group_role") == 1 or unit(ally, "is_healer") == true) then healers[guid] = true end
        end
        for _, row in ipairs(threats) do
            local enemy = row.unit
            -- 0.9.8 (user: "never pull; attack targets the tank is in combat with"): the tank's
            -- fight, or - with "Fight back" - what is already hitting us
            if (encounter.tank_engaged(tank, enemy) or (self_fighting and row.victim == unit(me, "get_guid")))
                and unit(enemy,"is_in_combat") ~= false
                and unit(me,"can_attack",enemy) == true
                and not encounter.controlled(enemy) and not decisions.blocked(enemy) then
                rows[#rows + 1] = row
            end
        end
        target = decisions.pick_target(rows, { origin = origin, me = unit(me, "get_guid"),
            tank = unit(tank, "get_guid"), healers = healers, members = ids, current = encounter.fallback_guid })
        encounter.fallback_guid = unit(target, "get_guid")
    else
        encounter.fallback_guid = nil
    end
    if (party_fighting or self_fighting) and opt.smart_target:get_state() == true then
        local role_now = profiles.select(current_class, current_spec)
        safe(opt.smart.tick, role_now ~= "melee" and role_now ~= "hybrid")
    elseif opt.smart then
        safe(opt.smart.release)
    end
    if party_fighting or self_fighting then
        target = encounter.focus_target(me, tank, target, threats, origin, self_fighting)
        target = encounter.restore_target(me, target, now)     -- 0.12.0: after an interrupt
        encounter.pull_target = target              -- the flee check follows the same enemy
    else
        encounter.focus_unit, encounter.focus_guid = nil, nil
    end
    local leader_pos = unit(leader, "get_position") or (encounter.last_tank and encounter.last_tank.point)
    view.leader = unit(leader, "get_name") or (encounter.last_tank and encounter.last_tank.name)
    view.leader_d2 = leader_pos and distance(origin, leader_pos)
    view.target, view.target_hp = unit(target, "get_name"), target and hp(target)
    -- 0.69.0 (user): ground within 15 yd of an enemy with Whirlwind (aura 8989) is unsafe for every walk
    local safe_point = encounter.whirlwind_safe(hostiles, field.make_safe(danger,origin,false))
    field.remember(members,safe_point,now)
    encounter.danger, encounter.spread = danger, decisions.spread_offset(unit(me, "get_guid"), ids)
    nav.set_zones(danger, origin)                  -- 0.87.0 (follow audit M7): unpulled enemies as AXIOM avoid_zones
    if not in_instance then
        if transfer:get_state() and unit(me,"is_in_combat") == false then
            return act("travel", travel(origin,me))
        end
        nav.release()
        return act("wait", "Waiting to enter a dungeon")
    end
    local role = profiles.select(current_class, current_spec)
    view.role = role
    encounter.log_target(target)                   -- 0.71.0: target.switch / STATE lines of the session log
    encounter.log_state(me, now, { origin = origin, target = target, leader = leader, pack = pack, role = role,
        fight = party_fighting or self_fighting })
    -- Standing in a hazard comes first, even mid-meal (audit D6).
    if not field.area_safe(origin.x,origin.y,origin.z) then
        escape_danger(leader, origin, danger, safe_point, now, key)
        return act("escape", "Leaving a dangerous area")
    end
    -- A meal in progress is finished before joining the leader's fight.
    -- the fight is on while an enemy is engaged or the tank is in combat (a party member's
    -- lingering combat flag alone must not hold off looting and resting)
    local fight_on = #pack > 0 or unit(leader, "is_in_combat") == true
    encounter.note_party_motion(me, leader, origin, now)          -- 0.51.0 / 0.52.0: the rest waits for the tank
    -- 0.67.0 (audit N3): written before finish_meal, which returns on every rest tick - the rest walk and the
    -- resting mover used the origin, danger map and clock from before the rest (a stale clock dropped every route)
    encounter.rest_context = { origin = origin, safe_point = safe_point, now = now, key = key }
    if encounter.finish_meal(me, members, role, fight_on, leader) then
        return act("rest", encounter.rest_walking and "Moving to the tank before resting" or encounter.resting and "Eating / drinking" or "Waiting for health / mana")
    end
    encounter.sync_target(me, target)
    encounter.begin_phase(me, leader, pack, now, party_fighting and #pack > 0)
    encounter.note_fought(pack, now)                          -- 0.53.0: loot every corpse of the fight
    encounter.assess_fight(pack, target)
    -- A follow walk must not outlive the fight's start: the rotation will not
    -- cast and facing waits while any walk of ours runs.
    -- 0.6.7: only when the target is in reach (30 yd melee, 40 yd otherwise). Farther than
    -- that the walk to the tank goes on - dropping it every tick left us standing.
    local melee_role = role == "melee" or role == "hybrid"
    local out_of_reach = encounter.out_of_reach(origin, target, melee_role and 30 or 40)

    -- 0.67.0 (audit N10): only once the fight is on - with a target but no engaged pack the walk was released here
    -- and started again by the follow below in the same tick, every tick
    if encounter.phase == "combat" then
        if target and nav.following() and not out_of_reach and not encounter.leash_walk(me, leader, origin, melee_role) then
            nav.release()
        end
    end
    if not role then
        note("role", "no combat profile for this class / specialization - not playing it")
        nav.release()
        return act("wait", "No combat profile for this class / specialization")
    end
    local target_name = view.target or "the target"
    local leader_name = view.leader or "the leader"
    if not nav.audit(safe_point, origin) then return act("move", "Route blocked - stopping") end
    -- 0.69.0 (user: "Whirlwind Aura SpellID: 8989 ... pause spell Casting, and keep player position away from the enemy
    -- mob by 15 yards"): first out of the 15 yd, then no new cast while our target spins (a healer still heals)
    local keeping = encounter.keep_from_whirlwind(origin, danger, now, key)
    if keeping then return act("move", keeping) end
    if encounter.whirlwind_on(target) and not (role == "healer" and injured) then
        return act("wait", "Whirlwind on " .. target_name .. " - casting paused")
    end
    if unit(me,"is_casting_spell") or unit(me,"is_channelling_spell") then
        local casting_at = unit(me,"get_active_spell_target")
        -- 0.65.0: a channel (Arcane Missiles) may name no target: keep facing the enemy it was sent at
        if unit(me,"can_attack",casting_at) ~= true then casting_at = opt.casting.channel_target(me, now) or casting_at end
        if unit(me,"can_attack",casting_at) == true then
            encounter.cast_view.proven(opt.view_guid(me, casting_at), now)   -- 0.66.0: casting at it = in sight
            encounter.protect_control(me,casting_at)
            -- 0.6.7: stay facing it - a target that moved behind us fails the cast
            if not nav.owns_movement() and not nav.movement_pending() then encounter.face(me, casting_at, 40) end
        end
        -- 0.67.0 (audit S4): a ground channel of ours (Blizzard) whose circle now holds a sheep, an unpulled enemy or
        -- an enemy about to come off the tank - or nothing - is stopped
        if unit(me, "is_channelling_spell") == true and aoe_dispatch.ground then
            local vetoed, why = false, nil
            if now - aoe_dispatch.ground.at <= encounter.GROUND_CHANNEL_S then
                vetoed, why = aoe_dispatch.ground_channel_veto({
                    unit = unit, alive = alive, safe = safe, controlled = encounter.controlled, me = me, tank = tank,
                    member_ids = ids, hostiles = safe(izi.enemies, 40) or {}, aoe_threat_pct = (encounter.tune_values()), now = now })
            end
            if vetoed then
                encounter.mage_aoe.cancelled(why or "area_channel_unsafe")      -- 0.71.0: the partial channel's reason
                aoe_dispatch.ground_done()
                opt.cancel_spells("area channel unsafe: " .. tostring(why or "?"))
                return act("cast", why == "empty_circle" and "Stopped the area channel: no enemy left in it"
                    or "Stopped the area channel: it would hit a controlled or unpulled enemy")
            end
        elseif aoe_dispatch.ground and now - aoe_dispatch.ground.at > 1.5 then
            aoe_dispatch.ground_done()          -- not channelling (an instant / cast-time ground spell): nothing to watch
        end
        -- 0.10.9: the enemy became immune to spells mid-cast: stop the cast
        if unit(me,"can_attack",casting_at) == true and encounter.immune_held(me, unit(me,"get_active_spell_id"), casting_at) then
            opt.cancel_spells("target immune")
            return act("cast", "Stopped casting: the enemy is immune to spells")
        end
        -- 0.8.0: a healer stops a direct heal whose target is already topped off
        if view.role == "healer" and unit(me,"can_attack",casting_at) ~= true
            and decisions.heal_wasted(unit(me,"get_active_spell_id"), casting_at, heal_catalog) then
            opt.cancel_spells("heal not needed")
            return act("heal", "Cancelled a heal that was no longer needed")
        end
        encounter.utility(me,target,pack,now)
        -- 0.79.0: Ice Lance at the tail of a Frostbolt / over Arcane Missiles (Polestar Party shatter rules)
        if current_class == 8 and target then
            local shatter = encounter.mage_tail(me, target, pack, now)
            if shatter then return act("cast", shatter) end
        end
        return act("cast", "Casting")
    end
    -- 0.62.0: a stationary spell was queued and has not started yet: no walk may turn us away before it goes out
    if opt.casting.settling(me, now) then return act("cast", "Starting a cast") end
    if encounter.finish_phase(me, leader, origin, safe_point, now, key, members, role) then return end
    if encounter.utility(me, target, pack, now) then return end
    -- 0.67.0 (audit, Phase 7): a Mage keeps one Polymorph on an add (mage_poly.lua decides; Spells tab box, off by
    -- default). After the interrupts, before damage. Our target / the skull is never sheeped (kill_guid).
    if current_class == 8 then
        local sheep = encounter.poly.tick(me, tank, encounter.phase == "combat" and pack or {}, now, {
            enabled = opt.mage_poly:get_state() == true, kill_guid = unit(target, "get_guid") })
        if sheep then return act("cast", sheep) end
    end
    -- An ally at 30% or less is healed before anything else, totems included.
    for _, ally in ipairs(members) do
        if hp(ally) <= 0.30 then
            local healed, patient = encounter.heal(me,members,role,now)
            if healed then return act("heal", "Emergency heal on " .. (unit(patient, "get_name") or "an ally")) end
            break
        end
    end
    if encounter.dispel(me, members, now) then return end
    if encounter.purge(me, target, now) then return act("dispel", "Purging " .. (unit(target, "get_name") or "the enemy")) end
    -- 0.67.0 (audit R11): a Mage / Priest near the tank's threat wands (spell_cast.wand_mana) instead of casting
    opt.casting.threat_wand = (current_class == 8 or current_class == 5) and target ~= nil
        and decisions.threat_throttle(unit(me, "get_threat_situation", target),
            unit(unit(target, "get_target"), "get_guid") == unit(me, "get_guid")) or nil
    local role_can_damage = damage_allowed(me, role, target)
    -- 0.17.0: a runner comes before the opener, totems and everything below. Turned to it
    -- first when we stand (a walk of ours already runs toward it).
    if target and role_can_damage and not opt.casting.wand_mana(me) and encounter.fleeing(target) and (role ~= "healer" or not injured) then
        if not nav.chasing() and not nav.owns_movement() and not nav.movement_pending()
            and encounter.face(me, target, 40) then
            return act("face", "Facing " .. (unit(target, "get_name") or "the target"))
        end
        if encounter.runner_cast(me, target, origin, now) then
            return act("attack", "Casting at fleeing " .. (unit(target, "get_name") or "the target"))
        end
    end
    -- 0.11.0: a Shaman's fight opens behind the tank - totems, no attack until it has aggro
    local opening = encounter.opening(me, tank, target, origin, safe_point, now, attackers)
    if opening then return act("totem", opening) end
    -- 0.10.2: auto attack as soon as the engaged target is in the game's melee range, also
    -- while still turning or closing in. 0.17.0: before the totems, which held it back for
    -- their whole order (a swing costs no global cooldown)
    if (role == "melee" or role == "hybrid") and target and encounter.within_party_range(leader, origin)
        and unit(target, "is_in_combat") == true and encounter.can_swing(me, target, origin)
        and not encounter.controlled(target) then
        melee_attack(me, target, now)
    end
    if encounter.cast_totems(me, leader, target, origin, now) then
        encounter.face_for_totems(me, target)        -- 0.16.0: turned to the enemy meanwhile
        return act("totem", "Placing totems")
    end
    if encounter.earthbind(me, target, origin, now) then return act("totem", "Earthbind Totem") end
    -- its own timer: a supply object holds next_supply for 20 s
    if hp(me) * 100 < health_limit:get() and now >= (encounter.next_health or 0) then
        encounter.next_health = now + 3
        if use_item(item_from(healthstone), true) then return act("item", "Using a health item") end
        local potion_id = safe(izi.best_health_potion_id)
        if potion_id and use_item(safe(izi.item, potion_id), true) then
            return act("item", "Using a health item")
        end
    end
    -- 0.54.0 (user: "Nova Packs"): a Mage, the box on, in a fight the tank holds - before the engine, which
    -- would stop the walk in; while a pass runs nothing else acts
    if current_class == 8 and role ~= "melee" and role ~= "hybrid" and opt.nova_packs:get_state() == true and encounter.phase == "combat"
        and tank and unit(tank, "get_guid") ~= unit(me, "get_guid") and not nav.impaired() then
        local nova_label = encounter.nova_packs_tick(me, tank, origin, pack, safe_point, now)
        if nova_label then return act(nova_label == "Frost Nova on the pack" and "cast" or "move", nova_label) end
    else
        encounter.nova_packs_stop()
    end
    local can_cast_damage = role_can_damage
    -- 0.10.6: below the mana floor only the swing goes on (finishing a runner still casts)
    local spend = can_cast_damage and not encounter.save_mana(me, role)
    local healing, patient = encounter.heal(me,members,role,now)
    if healing then return act("heal", "Healing " .. (unit(patient, "get_name") or "an ally")) end
    local gem_action, gem_label = encounter.mana_agate(me, now, true)
    if gem_action then return act(gem_action, gem_label) end
    local scroll = encounter.scrolls_tick(me, now)                       -- 0.79.0: Minor Evocation, Cryoblast...
    if scroll then return act("item", scroll) end
    local evoking = encounter.mage_evocation(me)
    if evoking then return act("cast", evoking) end
    if encounter.phase == "combat" and encounter.nearby_loot(me,origin,now) then return act("loot", "Looting") end
    if role == "healer" and injured then
        local need = decisions.need(injured)
        if not need or need <= 0 then injured = nil end
    end
    local preferred = encounter.preferred()
    -- 0.67.0 (audit R4): defensives (Ice Block at 15%...) every tick - they waited for damage to be blocked,
    -- and with encounter.preferred() always false a Mage that could cast never reached them
    if encounter.defend(me, now) then return act("defend", "Using a defensive") end
    local near_ally = encounter.within_party_range(leader, origin)
    -- 0.36.0 (user: "Ensure to always use player racials when in combat"): every class, the Mage engine included
    -- 0.68.0 (user): Eureka! whenever it is off cooldown in combat (the engine casts it once per fight)
    if unit(me,"is_in_combat") == true and encounter.rotation.eureka(me, racial_enabled:get_state()) then
        return act("racial", "Eureka!")
    end
    if unit(me,"is_in_combat") == true
        and encounter.rotation.racials(me,target,pack,racial_enabled:get_state(),attackers) then
        return act("racial", "Using a racial ability")
    end
    -- Face the target before attacking. Not during our own walk: turning
    -- stops it, the walk turns us away again, and the two never settle.
    if near_ally and not nav.chasing() and not nav.owns_movement() and not nav.movement_pending()
        and encounter.face(me, target, 40) then return act("face", "Facing " .. target_name) end
    if target and (role ~= "healer" or not injured) then
        local wand = encounter.wand(me, target, leader, origin, now, key, safe_point, role, pack)
        if wand then return act("attack", wand) end
    end
    -- a retreating enemy: no step-by-step chase (encounter.pursue)
    if target and near_ally and (role == "melee" or role == "hybrid") then
        local doing = encounter.pursue(me, leader, target, origin, safe_point, now, can_cast_damage)
        if doing then return act("chase", doing .. target_name) end
    end
    -- the shared rotation drops area spells while they would pull
    -- 0.67.0 (audit S1): the engine's own area spells (Arcane Explosion...) wait for the same pull delay, threat
    -- and mana gates as the Spells tab's area list (aoe_dispatch.engine_aoe_ok), for every class
    local gate_pct, gate_delay = encounter.tune_values()
    safe(encounter.rotation.set_aoe, target == nil or (encounter.aoe_safe(target) and aoe_dispatch.engine_aoe_ok({
        unit = unit, me = me, pack = pack, now = now, pull_since = encounter.fight_started,
        aoe_delay = gate_delay, aoe_threat_pct = gate_pct })))
    safe(encounter.rotation.set_interrupts, encounter.interrupts_on())
    safe(encounter.rotation.set_owned_area, encounter.owned_area())          -- 0.71.0: Rank 1 area spells are ours
    encounter.rank_update(me, target, pack)                                  -- 0.75.0: mana-aware spell ranks
    safe(encounter.rotation.set_rank_pick, encounter.ranks.enabled and encounter.rank_pick or nil)
    safe(encounter.rotation.set_shocks_held, encounter.shocks_held(now))
    safe(encounter.rotation.set_spells, not (target and encounter.SPELL_CLASSES[current_class]
        and decisions.spell_immune(target)))
    safe(encounter.rotation.set_nukes, not encounter.enhancement()
        or (target ~= nil and encounter.fleeing(target)))
    local melee = role == "melee" or role == "hybrid"
    -- Positioning now follows the same list combat actually casts (rangedsingle), so a
    -- shorter-range Single Target spell pulls the character in rather than leaving it
    -- standing at a stale, longer-range distance (user: "navigation logic for using
    -- spells with less range").
    local follow_min, follow_max, attack_min, attack_max = decisions.spacing(current_class,role,
        rotation(current_key,role == "healer" and "healing" or "rangedsingle",defaults))
    encounter.attack_reach = attack_max             -- 0.78.0: the reach a target is chosen within (encounter.reaches)
    if encounter.enhancement() then follow_min, follow_max, encounter.spread = 3, 8, 0 end   -- 0.10.0
    if not melee then encounter.spread = 0 end        -- 0.21.0: casters keep the set distance behind the tank
    -- 0.65.0 (user: "Move player into range for spells like Arcane Explosion"): the area-spell dispatcher runs for
    -- every rotation again (0.64.0 left it behind encounter.preferred(), always false): it walks in for a self-centred
    -- spell and casts the area spells ticked on the Spells tab (rangedmulti / meleemulti) with the pull wait and threat gate
    if spend and near_ally and (role ~= "healer" or not injured) and target then
        local tune_pct, tune_delay = encounter.tune_values()
        local acted, action = aoe_dispatch.try_aoe({
            aoe_threat_pct = tune_pct, aoe_delay = tune_delay,
            unit = unit, alive = alive, safe = safe, izi = izi, nav = nav, controlled = encounter.controlled,
            me = me, target = target, tank = tank, pack = pack, member_ids = ids,
            -- 0.37.0: the enemies the object manager's unit_helper lists around the player join the hostiles
            hostiles = encounter.enemy_scan.merge(hostiles, encounter.enemy_scan.around(
                encounter.enemy_scan.helper(), unit(me, "get_position")), function(u) return unit(u, "get_guid") end),
            origin = origin, now = now, selected_spells = selected_spells, pull_since = encounter.fight_started,
            order = rotation(current_key, melee and "meleemulti" or "rangedmulti", defaults),
            safe_point = safe_point, world_key = key, world_fn = world, clock = core.time,
            destination_allowed = function(dest) return encounter.within_party_range(leader, dest) end,
            allow = function(id) return not encounter.immune_held(me, id, target) and not encounter.interrupt_held(me, id) end,
            report_drift = aoe_dispatch.report_drift,
            report_skip = function(id, name)        -- 0.67.0: a ticked area spell with no measured radius
                note("aoe_skip_" .. tostring(id), tostring(name or id) .. " is ticked but has no measured area radius: not cast.")
            end,
            face_point = function(point) return encounter.face_position(me, point, 60) end,
            range_of = function(id) local r = safe(core.spell_book.get_spell_range_data, id) return type(r) == "table" and r.max or nil end,
            -- 0.71.0: Rank 1 Blizzard / Arcane Explosion, the full-channel gate, the channel tracker and the log
            rank_of = encounter.aoe_rank,
            ground_gate = function(id, center, radius, minimum)
                return encounter.ground_gate(me, tank, origin, pack, id, center, radius, minimum)
            end,
            on_ground_cast = function(id, hits) encounter.blizzard_started(me, id, hits, now) end,
            log = encounter.log_event,
        })
        if acted then
            if action == "holding" then return act("cast", "Stopping for an area cast") end
            if action == "moving" then return act("move", "Moving into area spell range") end
            encounter.tuning.area_cast(now, encounter.tank_held(tank, pack))
            return act("attack", "Area attack on " .. target_name)
        end
    end
    -- 0.67.0 (audit T3): after an Arcane Explosion from inside the pack, step back out once no more area casts go
    if current_class == 8 and not melee then
        -- 0.80.0: the step out of the pack after an Arcane Explosion only under 30 % health
        local stepping = encounter.mage_may_retreat(me) and encounter.ae_step_out(leader, origin, pack, safe_point, now, key)
        if stepping then return act("move", stepping) end
    end
    if current_class == 8 and not melee then
        local escaped = encounter.mage_escape(me, leader, origin, safe_point, now, key, threats, attack_max)
        if escaped then return act(escaped == "Frost Nova" and "cast" or "move", escaped) end
    end
    -- a fleeing target is followed out of the tank's 35 yd leash
    local runner = target and encounter.fleeing(target)
    -- 0.51.0: in and out of combat the spot in range stays within the leash of the tank
    local position_leash = encounter.COMBAT_LEASH_YD
    -- 0.57.0: aim inside the spell's own range when a cast was refused for range (cast_view need)
    if not melee and (injured or target) and encounter.position(me, injured or target,
        (not injured and runner) and nil or leader,origin,safe_point,now,key,attack_min,
        opt.view_max(me, injured or target, attack_max, now),position_leash) then
        return act("move", "Moving into range of " .. (unit(injured or target, "get_name") or target_name))
    end
    -- 0.37.0 (user: "ensure player position is near party members when party in combat"): a ranged / healer
    -- character that has drifted past COMBAT_LEASH_YD (+ slack) from the tank is brought back to the follow window
    -- (out of combat the same window is held by the plain follow below).
    -- 0.67.0 (audit N4): checked BEFORE the rotation - the rotation returned "acted" on every cast, so the catch-up
    -- was reached only when it had nothing to cast, and the character kept casting from 28 yd as the tank pulled on
    if encounter.combat_leash(me, leader, origin, target, melee) then
        encounter.catch_up(leader, origin, follow_min, follow_max, safe_point, now, key, me)
        return act("follow", "Staying near " .. (view.leader or "the tank") .. " in combat")
    end
    if not preferred and spend and target and (role ~= "healer" or not injured)
        and near_ally and not out_of_reach     -- 0.6.7: get there first
        -- 0.9.8: a melee closes to its target first; a ranged cast must not hold it out of reach
        and (not melee or encounter.in_melee(me, target, origin))
        and not (opt.behind_walk and nav.chasing())          -- 0.10.3: let the step finish
        and (melee or opt.view_try(me, target, opt.VIEW_PROBE_ID, now))   -- 0.56.0: the sight walk below instead
        and encounter.auto_rotate(me, target, origin, now, melee, pack, attackers) then
        return act("attack", "Attacking " .. target_name)
    end
    if melee and target then
        if chase_melee(me, target, leader, origin, safe_point, now, key, false, runner) then
            if preferred and spend and near_ally and current_class == 7 and unit(target, "is_moving") == true then
                local slow = safe(izi.spell, 8056)
                if slow and safe(slow.is_usable_while_moving, slow) == true then cast({8056}, target, me, now) end
            end
            -- 0.10.2: abilities while closing the last yard (the walk is not stopped)
            if not preferred and spend and near_ally and encounter.can_swing(me, target, origin)
                and not opt.behind_walk then
                encounter.auto_rotate(me, target, origin, now, melee, pack, attackers)
            end
            return act("chase", (runner and "Chasing fleeing " or "Closing on ") .. target_name)
        end
        if encounter.in_melee(me, target, origin) then
            encounter.face(me, target, 40)          -- 0.6.7: the chase just ended, turn now
            act("attack", "Attacking " .. target_name)
        elseif not preferred and spend and near_ally and encounter.can_swing(me, target, origin)
            and encounter.auto_rotate(me, target, origin, now, melee, pack, attackers) then
            -- 0.10.2: no walk could be started to 4 yd: fight from the game's melee range
            return act("attack", "Attacking " .. target_name)
        end
    else
        nav.end_chase()
        last_swing_target = nil
    end
    if use_combat_extras(me, target, origin, now, false) then
        return act("item", "Using equipment")
    end
    if preferred and spend and near_ally and (role ~= "healer" or not injured) and target then
        local pos = unit(target, "get_position")
        if pos then
            if melee and encounter.can_swing(me, target, origin)
                and cast(rotation(current_key, "meleesingle", defaults, dps_rotation), target, me, now) then
                return act("attack", "Attacking " .. target_name)
            end
            if distance(origin, pos) <= 900 and cast(rotation(current_key, "rangedsingle", defaults, not melee and dps_rotation or nil),
                target, me, now) then return act("attack", "Attacking " .. target_name) end
        end
    end
    local sight_target = role == "healer" and injured or role == "ranged" and target
    if sight_target and unit(sight_target,"get_guid") ~= unit(me,"get_guid") then
        local pos = unit(sight_target, "get_position")
        local guid = unit(sight_target, "get_guid")
        -- 0.66.0 (log 19:28: a sight walk after nearly every cast): the game's spell line of sight is the one that
        -- decides a cast; while it (or our cast at the unit) says clear, AXIOM's navmesh ray starts no walk
        if pos and guid and distance(origin, pos) <= 900
            and not (encounter.cast_view.clear(opt.view_guid(me, sight_target), now)
                or encounter.cast_view.read(opt.view_guid(me, sight_target), me, sight_target, opt.VIEW_PROBE_ID, now) == true)
            and nav.sight(origin, pos, guid, now, key,
                -- 0.67.0 (audit N9): in a fight the sight spot stays inside the leash of the tank
                (encounter.phase == "combat" and leader and unit(leader, "get_guid") ~= unit(me, "get_guid"))
                    and function(x, y, z) return safe_point(x, y, z) and encounter.leashed_spot(leader, x, y, z) end
                    or safe_point, core.time, world,
                function() if alive(sight_target) then return unit(sight_target, "get_position") end end,
                function() return unit(me, "get_position") end,
                attack_max, math.max(attack_min, math.min(8, attack_max - 4))) then
            return act("move", "Moving for line of sight")
        end
    end
    local following = activity.who(leader_name, view.leader_d2)
    if encounter.phase == "combat" then
        -- 0.6.7: the tank fights something out of our reach (the chase stops at 30 yd and
        -- ranged positioning at 60): follow the tank in instead of standing still
        -- The party fights and the tank is not beside us: go to the tank at once.
        if target and out_of_reach then
            encounter.catch_up(leader,origin,follow_min,follow_max,safe_point,now,key,me)
            return act("follow", "Following " .. following .. " to " .. target_name)
        end
        if not target then
            encounter.catch_up(leader,origin,follow_min,follow_max,safe_point,now,key,me)
            return act("follow", "Following " .. following .. " in combat")
        end
        if activity.kind ~= "attack" then act("combat", "In combat with " .. target_name) end
        return
    end
    -- 0.83.0 (follow audit F2, log 15:52:12: a buff cast, then the follow resumed behind the walking tank): buffs, the
    -- soulstone and supply items wait while the tank walks (encounter.party_moving, as the conjures already do)
    if not target and unit(me,"is_in_combat") == false and not encounter.party_moving(now)
        and support(me,members,origin,now) then
        return act("buff", "Buffing the group / using supplies")
    end
    encounter.catch_up(leader, origin, follow_min, follow_max, safe_point, now, key, me)
    if nav.owns_movement() or nav.movement_pending() then
        -- 0.52.0: a rest that waits for the tank to stop says so
        return act("follow", "Following " .. following .. (encounter.rest_waiting and " - rest waits until the tank stops" or ""))
    end
    return act("follow", "With " .. following)
end

-- 0.61.0: what the character is doing (follow / loot / rest / attack ...), logged when it changes kind, so a
-- session log shows how long each follow, loot and rest took
activity.on_change = function(kind, text) safe(opt.log.line, "act", tostring(kind) .. ": " .. tostring(text)) end

-- ============================================================================
-- 0.18.0 FOLLOW OUTSIDE A DUNGEON (outdoor.lua)
encounter.outdoor = require("outdoor").new({
    nav = nav, travel = dungeon_travel, field = field, unit = unit,
    names = function() return follow_names:get_text() or "" end,
    transfer = function() return transfer:get_state() end,
    defend = function(me, now) return encounter.travel_defend(me, now) end,
})

-- ============================================================================
-- GROUP PROMPTS AND DEATH (audit D2 / D5): prompts.lua decides; the one
-- game-event callback queues, the update tick answers (answer_prompts).
-- ============================================================================
local prompts = require("prompts")
core.register_on_game_event_callback(function(name, args)
    if name == "CHAT_MSG_WHISPER" then
        safe(auto_reply.on_whisper, args)
        return
    end
    -- Boss fights announced by the game: the big-fight plan (full totems, mana floor, Earthbind)
    -- starts at the pull instead of waiting for is_boss / classification guesses.
    if name == "ENCOUNTER_START" then
        encounter.boss_fight, encounter.big_fight = true, true
        return
    elseif name == "ENCOUNTER_END" then
        encounter.boss_fight = false
        return
    end
    if name == "COMBAT_LOG_EVENT_UNFILTERED" then
        local st = opt.swing()
        if st then safe(st.on_combat_log, args) end          -- 0.67.0 (audit A8): an engine error never ends the event handler
        local shaman = package.loaded["rotations/shaman"]
        if shaman and type(shaman.on_combat_log) == "function" then safe(shaman.on_combat_log, args) end
        return
    end
    prompts.on_event(name, args, core.time())
end)
-- a client without one of these calls simply answers nothing
local function native(group, name)
    local t = core[group]
    return type(t) == "table" and t[name] or nil
end
local loot_need = require("loot_need")
local need_api = {
    info = function(link) return safe(native("quests", "get_item_info"), link) end,
    stats = function(link) return safe(native("inventory", "get_item_stats"), link) end,
    tooltip = function(link) return safe(native("game_ui", "get_hyperlink_tooltip"), link) end,
    worn = function(slot)
        return safe(function()
            local get_link = native("inventory", "get_inventory_item_link")
            if not get_link then return nil end
            local link = get_link(slot)
            if link == nil or link == "" then return false end
            return {
                link = link,
                info = safe(native("quests", "get_item_info"), link),
                stats = safe(native("inventory", "get_inventory_item_stats"), slot),
                tooltip = safe(native("game_ui", "get_hyperlink_tooltip"), link),
            }
        end)
    end,
}
local prompt_api = {
    roll_info = function(id) return safe(native("game_ui", "get_loot_roll_item_info"), id) end,
    need = function(id, info)
        local me = safe(izi.me)
        local class = unit(me, "get_class")
        if not class then return nil, "player data not loaded" end
        local spec = unit(me, "get_specialization_id")
        if not spec or spec == 0 then spec = class == current_class and current_spec or nil end
        local link = safe(native("game_ui", "get_loot_roll_item_link"), id)
        return loot_need.decide(info, link, { class = class, spec = spec,
            level = unit(me, "get_level"), dual_wield = safe(native("spell_book", "is_spell_known"), 674) == true },
            need_api)
    end,
    roll = function(id, kind) return safe(native("input", "roll_on_loot"), id, kind) end,
    ready = function(is_ready) return safe(native("input", "confirm_ready_check"), is_ready) end,
    answer_resurrect = function(accept) return safe(native("input", "answer_resurrect"), accept) end,
    has_role_check = function() return safe(native("input", "has_role_check")) end,
    accept_role = function(...) return safe(native("input", "accept_role_check"), ...) end,
    use_soulstone = function() return safe(native("input", "use_soulstone")) end,
    answer_invite = function(accept) return safe(native("input", "answer_group_invite"), accept) end,
    has_proposal = function() return safe(native("input", "has_dungeon_proposal")) end,
    accept_proposal = function(accept) return safe(native("input", "accept_dungeon_proposal"), accept) end,
    log = function(message) note("prompt:" .. message, message) end,
}
function opt.finder_input(name, ...)
    local ok, err = pcall(native("input", name), ...)
    if not ok then note("queue:" .. name, "Dungeon Finder " .. name .. " failed: " .. tostring(err)) end
    return ok
end
opt.queue_api = {
    clear = function(category) return opt.finder_input("clear_dungeon_selections", category) end,
    select = function(category, dungeon) return opt.finder_input("select_dungeon", category, dungeon) end,
    join = function(category, flags) return opt.finder_input("join_dungeon", category, flags) end,
    log = function(message) note("queue:" .. message, message) end,
}
local function answer_prompts(now)
    local me = safe(izi.me)
    if now >= (opt.next_role_read or 0) then
        opt.next_role_read = now + 1
        if unit(me, "is_in_combat") ~= true or enabled:get_state() ~= true or paused then opt.casting.reset_combat() end
        local class = unit(me, "get_class")
        opt.finder_role = opt.queue.role(class, unit(me, "get_specialization_id"), function(tab_index)
            local info = safe(core.game_ui.get_talent_tab_info, tab_index)
            return type(info) == "table" and info.points_spent or nil
        end, class == 11 and unit(me, "buff_up", {5487, 9634}) == true)
    end
    local dead = me ~= nil and unit(me, "is_dead_or_ghost") == true
    local fighting = false
    for _, entry in ipairs(safe(core.object_manager.get_party_members) or {}) do
        if entry.object and unit(entry.object, "is_in_combat") == true then fighting = true break end
    end
    if me and unit(me, "is_in_combat") == true then fighting = true end
    prompts.tick(prompt_api, {
        running = enabled:get_state() == true and not paused,
        rolls = opt.loot_roll:get_state() == true,
        need = opt.loot_need:get_state() == true,
        invites = opt.accept_invites:get_state() == true,
        proposals = opt.accept_lfg:get_state() == true,
        alive = me ~= nil and not dead,
        dead = dead,
        role = opt.finder_role,
        party_fighting = fighting,
    }, now)
    local kind = tostring(safe(core.get_instance_type) or ""):lower()
    safe(opt.queue.tick, opt.queue_api, {
        enabled = opt.queue_on:get_state() == true and enabled:get_state() == true and not paused,
        role = me and opt.finder_role,
        in_instance = kind == "party" or kind == "raid",
        busy = dead or fighting or dungeon_travel.active() or unit(me, "is_on_taxi") == true,
        proposal = safe(native("input", "has_dungeon_proposal")) == true,
        party_others = #(safe(core.object_manager.get_party_members) or {}),
    }, now)
end

-- WINDOW (0.6.0): Zygor Questing's ui.lua framework (user: "Use the Zygor
-- Questing ui.lua theme, with the needed tabs, buttons, textbox and other
-- elements for the Auto Dungeon logic").
-- ============================================================================
-- 0.6.1 (user: "it should use the theme like all the other products"): ui.lua
-- is products_src/forever/zygor_forever/ui.lua, the Forever products' purple
-- native_chrome theme (banner logo, 960 x 695 window) - see its header. Every setting above is adopted
-- into the menu under its own saved id; the framework draws the checkbox and
-- slider rows, the text boxes, the tabs, the status panel and Start / Pause /
-- Stop, in the Master Farmer artwork once it has loaded. Lists and buttons
-- that belong to Auto Dungeon (party roster, dungeons, spell order, bag
-- items) are drawn per tab with the same theme. Starting any action (Start,
-- Go To Party, a dungeon trip) opens the status pop-up and hides the window.
local AD_VERSION = "0.88.0"
encounter.version = AD_VERSION                     -- 0.71.0: the session log's context line
safe(opt.log.start, "Auto Dungeon " .. AD_VERSION)
local enums = require("common/enums")
local color = require("common/color")
local vec2 = require("common/geometry/vector_2")
local window_enums = enums.window_enums
local closing = false

-- 0.48.0 (user: "use the same theme as the questing plugins" -> the Zygor Forever layout): Zygor
-- Forever's window, 960 x 695 set every frame, fitted to the screen by the framework, its default theme
local WIN_W, WIN_H = 960, 695

-- the status pop-up (declared before the menu: the window's close handler reads it)
local pop = { window = core.menu.window("auto_dungeon_status_v2"), on = false, shown = false, hid_main = false }
local menu = ui.new({
    native_chrome = true,
    font = "",                                  -- the built-in typeface, as Zygor Forever
    id = "auto_dungeon_main_v5",
    name = "MASTER FARMER",
    version = AD_VERSION,
    header_text = "Forever Auto Dungeon",
    subtitle = "Forever Auto Dungeon - Follow, Assist, Heal and Rest",
    footer = "Contact Us On Discord: 1stblizz",
    size = { w = WIN_W, h = WIN_H },
    fit_to_screen = true,
    restore_label = "Auto Dungeon",
    close_tooltip = "Stops Auto Dungeon and closes the product. While the status pop-up is up it only hides this window.",
    position = { x = 80, y = 180 },
    nav = "top",
    product = "Forever Auto Dungeon - Follow, Assist, Heal and Rest",
    -- 0.48.0: seven tabs as Zygor Forever. Limits, Gear and the Mage engine -> Casting (shown as Combat); Items -> Resting;
    -- Settings -> Casting / Party / Navigation. Every setting keeps its saved id.
    tabs = {
        { id = "general", label = "General" },                 -- 0.53.0: was Overview (as Polestar / Zygor)
        { id = "party", label = "Party" },
        { id = "travel", label = "Dungeons" },
        { id = "spells", label = "Spells" },                   -- 0.63.0: as Zygor / Polestar Questing
        -- 0.65.0 (user: "remove the COMBAT tab, use the Spells tab to set spells to be used in combat rotation"):
        -- the Combat tab's rows are the Spells tab's Buffs & Totems and Settings views (every saved id kept)
        { id = "resting", label = "Resting" },
        { id = "navigation", label = "Navigation" },
    },
    -- 0.15.0: opened from the pop-up during a run or trip, the X goes back to the pop-up
    -- (the run goes on); otherwise it closes Auto Dungeon as before
    on_close = function()
        if pop.gui_open and (enabled:get_state() == true or dungeon_travel.active()) then
            pop.gui_open = false
            return
        end
        closing = true
    end,
})

-- ---------------------------------------------------------------------------
-- the settings, adopted under their saved ids
-- ---------------------------------------------------------------------------
menu:adopt("checkbox", "auto_dungeon_loot", opt.loot, { tab = "general", label = "Auto Loot Corpses",
    tooltip = "After a fight, walk to and loot every corpse of that fight (up to 60 yards away) and any other lootable corpse within 35 yards, nearest first. Then return to the party (within 8 yards of the tank). Off: corpses are left alone." })
menu:adopt("checkbox", "auto_dungeon_loot_need", opt.loot_need, { tab = "general",
    label = "Need Roll On Gear Upgrades",
    tooltip = "Need on usable gear that improves your equipped gear, including upgrades you can wear at a higher level. The loot window must allow Need." })
menu:adopt("checkbox", "auto_dungeon_death_run", opt.death_run, { tab = "general",
    label = "Run Back After Dying In A Dungeon",
    tooltip = "Dead in a dungeon: the spirit is released after 2 seconds and the ghost runs back from the graveyard through the entrance (AXIOM) to rejoin the party. Also picks up a ghost after a reload or a manual release." })
menu:adopt("checkbox", "auto_dungeon_corpse_run", opt.corpse_run, { tab = "general",
    label = "Corpse Run After Dying Outdoors",
    tooltip = "Dead outside a dungeon: release the spirit after a few seconds, run to the corpse (AXIOM) with a line and distance on screen, resurrect there, then start the interrupted dungeon trip again." })
menu:adopt("checkbox", "auto_dungeon_flee", opt.flee, { tab = "general",
    label = "Flee To The Entrance (Never Fight Back)",
    tooltip = "On a dungeon trip: keep armor and shield auras up, use the class defensives and escapes (a Mage: Ice Armor, Mana Shield, Ice Barrier, Frost Nova, Blink, Ice Block) and keep walking. Nothing is attacked and the trip is not paused for a fight. Off: the Fight Back Outside Dungeon box decides." })
menu:adopt("checkbox", "auto_dungeon_rest", opt.rest, { tab = "general", label = "Eat And Drink Between Pulls",
    tooltip = "After looting, eat / drink when health or mana is under the Resting tab lines, once the tank stands still, until both are at 80%; then follow the tank again. While the party fights, only at or under the Party Fight line (Resting tab)." })
menu:adopt("checkbox", "auto_dungeon_defend_self", opt.defend, { tab = "general", label = "Fight Back When Attacked",
    tooltip = "With no tank target, fight the enemy hitting you, a healer, then anyone but the tank." })
menu:adopt("checkbox", "auto_dungeon_fight_back_outside", opt.fight_outside, { tab = "general",
    label = "Fight Back Outside Dungeons",
    tooltip = "Outside a dungeon (following the party, travelling, waiting), attack the enemy that attacks you instead of walking on. Off: you are not defended outside a dungeon." })
menu:adopt("checkbox", "auto_dungeon_smart_target", opt.smart_target, { tab = "general",
    label = "Smart Target Selection",
    tooltip = "Rank the enemies of the tank's fight with the Target Selector (party's target, low health, nearest, least threat; casters favour groups). Never pulls: only enemies already fighting are used. Your own Target Selector settings are untouched (a temporary override while fighting). Off: the lowest-health rule." })
menu:adopt("checkbox", "auto_dungeon_cc_helper", opt.cc_helper, { tab = "general",
    label = "Respect Crowd Control",
    tooltip = "Also ask the Sylvanas pvp_helper whether an enemy is under a crowd control that damage breaks (Polymorph, Sap, Blind ...). Such an enemy is not targeted and no area spell covers it. Roots are not counted. Off: only Auto Dungeon's own list." })
menu:adopt("checkbox", "auto_dungeon_interrupts", opt.interrupts, { tab = "general", label = "Enable Interrupts",
    tooltip = "Interrupt casts and channels of enemies fighting the party (Shaman: Rank 1 Earth Shock). Off: no interrupt spell is used and no target is switched for one; the rest of combat is unchanged." })
menu:adopt("checkbox", "auto_dungeon_active_racials", racial_enabled, { tab = "spells",
    label = "Use Racial Abilities",
    tooltip = "Use the racials ticked in the list below in a fight: the shared engine picks the moment (burst as a fight starts, survival when hurt, melee in reach). Off: no racial is used." })
menu:adopt("checkbox", "auto_dungeon_adaptive", opt.adaptive, { tab = "spells", label = "Adaptive Rotation",
    tooltip = "Learns, per character, what kills fastest and casts that: reads every spell you cast and the damage it does, "
        .. "orders the ticked damage spells by damage per second of casting (by damage per mana when low on mana), "
        .. "casts a spell that kills the target now first and skips DoTs and cooldowns in fights too short for them. "
        .. "Untick for the plain built-in order." })

menu:adopt("checkbox", "auto_dungeon_follow_dps", opt.follow_dps, { tab = "party",
    label = "Follow A DPS Of My Kind",
    tooltip = "Casters (and healers) follow a casting / ranged DPS, melee follow a melee DPS (the game's Damage role, else "
        .. "class; Shaman and Druid are judged by how close they fight). Comes before Follow The Party Tank; a "
        .. "Follow Priority name still wins. No such DPS in the party: the tank is followed." })
menu:adopt("checkbox", "auto_dungeon_follow_tank", opt.follow_tank, { tab = "party",
    label = "Follow The Party Tank",
    tooltip = "Follow the group's tank (its assigned Tank role, else the tank guess) everywhere, ahead of the Follow priority names." })
menu:adopt("checkbox", "auto_dungeon_accept_invites", opt.accept_invites, { tab = "party",
    label = "Accept Party Invites",
    tooltip = "While Auto Dungeon runs, accept every party invite." })
menu:adopt("checkbox", "auto_dungeon_accept_lfg", opt.accept_lfg, { tab = "party",
    label = "Accept Dungeon Finder Groups",
    tooltip = "While Auto Dungeon runs, accept the Dungeon Finder 'group found' popup. To queue by itself, use Queue For Selected Dungeons (Dungeons tab)." })
menu:adopt("checkbox", "auto_dungeon_buff_party", opt.buff_party, { tab = "party",
    label = "Buff Party Members",
    tooltip = "Out of combat, cast the buffs you selected (Spells tab, Buffs & Totems) on party members that can take them. Off: only buffs on yourself. The spells that can be cast on party members are listed under Go To Party." })
menu:adopt("text_input", "auto_dungeon_follow_names", follow_names, { tab = "party", label = "Follow Priority (Names)",
    tooltip = "Character names separated by commas; the first one found in the party is followed. Empty: the party's tank. Click a party member below to set it." })

menu:adopt("checkbox", "auto_dungeon_transfer", transfer, { tab = "travel",
    label = "Travel To The Dungeon",
    tooltip = "Outside an instance, travel (flight, then AXIOM walk) to the entrance below and go in. Off: wait outside until the party is inside." })
menu:adopt("text_input", "auto_dungeon_flight", flight, { tab = "travel", label = "Flight Point Name",
    tooltip = "The flight point to fly to before walking to the dungeon entrance. Empty: the nearest known one." })
menu:adopt("text_input", "auto_dungeon_entrance", entrance, { tab = "travel", label = "Dungeon Entrance (Map, X, Y, Z)",
    tooltip = "The dungeon entrance as four numbers separated by commas or spaces: map id, X, Y, Z. The Dungeons tab fills this for a selected dungeon." })
menu:adopt("checkbox", "auto_dungeon_queue_on", opt.queue_on, { tab = "travel",
    label = "Queue For Selected Dungeons",
    visible_if = function() return opt.queue_open == true end,
    tooltip = "While Auto Dungeon runs outside an instance, request the selected dungeons with your detected role." })

-- 0.9.3: the text fields are kept in a data file - save_input keeps only whole numbers
opt.fields = require("fieldstore").new({
    read_data_file = function(f) return safe(core.read_data_file, f) end,
    create_data_file = function(f) return safe(core.create_data_file, f) end,
    create_data_folder = function(f) return safe(core.create_data_folder, f) end,
    write_data_file = function(f, d) return safe(core.write_data_file, f, d) end,
    time = function() return core.time() end,
    log_error = function(m) safe(core.log_error, m) end,
}, {
    { "follow_names", follow_names }, { "flight", flight }, { "entrance", entrance }, { "healthstone", healthstone },
    { "flask", flask }, { "supplies", supplies }, { "soulstone", soulstone },
    { "dps_rotation", dps_rotation }, { "healing_rotation", healing_rotation },
    { "queue_dungeons", opt.queue },
})

menu:adopt("slider_int", "auto_dungeon_health_limit", health_limit, { tab = "spells", min = 1, max = 100,
    label = "Emergency Items Below Health %",
    tooltip = "Use a healthstone, potion or survival racial when your health falls under this." })
menu:adopt("slider_int", "auto_dungeon_heal_limit", heal_limit, { tab = "spells", min = 1, max = 100,
    label = "Heal Allies Below Health %",
    tooltip = "A healer heals a party member under this health." })
menu:adopt("slider_int", "auto_dungeon_hybrid_limit", hybrid_limit, { tab = "spells", min = 1, max = 100,
    label = "Off-Healer: Heal Allies Below Health %",
    tooltip = "A class that can heal but is not the healer (Paladin, Shaman, Druid, Priest in a damage role) heals a party member under this health." })
for _, row in ipairs(resource_limits) do
    menu:adopt("slider_int", "auto_dungeon_min_" .. row[1], row[3], { tab = "spells", min = 0, max = 100,
        label = row[1]:sub(1, 1) .. row[1]:sub(2):lower() .. " Minimum For Damage %",
        tooltip = "Damage spells are cast only while this resource is above this %; healing and defensives are not limited." })
end

do
    local slot_names = { "Head", "Neck", "Shoulders", "Shirt", "Chest", "Waist", "Legs", "Feet", "Wrists", "Hands",
        "Ring 1", "Ring 2", "Trinket 1", "Trinket 2", "Back", "Main Hand", "Off Hand", "Ranged", "Tabard" }
    for slot = 1, 19 do
        menu:adopt("checkbox", "auto_dungeon_use_slot_" .. slot, slot_enabled[slot], { tab = "spells",
            label = "Use " .. slot_names[slot] .. " (Slot " .. slot .. ")",
            tooltip = "Use this equipped item's on-use effect in combat.", visible_if = function()
                for _, item in ipairs(equipped) do if item.slot == slot then return true end end
                return false
            end })
    end
end

menu:adopt("text_input", "auto_dungeon_healthstone", healthstone, { tab = "resting", label = "Healthstone Item ID",
    tooltip = "The health item used below Emergency Items Below Health % (Spells tab, Settings). Use Pick Healthstone to pick it from your bags." })
menu:adopt("text_input", "auto_dungeon_flask", flask, { tab = "resting", label = "Flask Item ID, Buff ID",
    tooltip = "Two numbers, the flask's item id then its buff id, e.g. 13512, 17626. The flask is used out of combat whenever the buff is missing." })
menu:adopt("text_input", "auto_dungeon_supply_objects", supplies, { tab = "resting", label = "Supply Object IDs",
    tooltip = "World objects to use when you stand within 16 yards (a repair anvil, a refreshment table): their ids separated by commas." })
menu:adopt("text_input", "auto_dungeon_soulstone", soulstone, { tab = "resting", label = "Soulstone Spell ID, Aura ID",
    tooltip = "Two numbers, the soulstone spell id then its aura id. The tank is soulstoned out of combat whenever the aura is missing." })

local rest_on = function() return opt.rest:get_state() == true end
menu:adopt("slider_int", "auto_dungeon_rest_eat_to", opt.eat, { tab = "resting", min = 50, max = 95,
    label = "Eat Below Health %", visible_if = rest_on,
    tooltip = "Out of combat, a rest starts when health is under this; it then runs until health and mana are both at 80%." })
menu:adopt("slider_int", "auto_dungeon_rest_drink_to", opt.drink, { tab = "resting", min = 50, max = 95,
    label = "Drink Below Mana %", visible_if = rest_on,
    tooltip = "Out of combat, a rest starts when mana is under this; it then runs until health and mana are both at 80%." })
-- 0.53.0 (user: "if party is in combat but player health or mana is =< 20% then eat/drink before starting DPS")
menu:adopt("slider_int", "auto_dungeon_fight_rest_below", opt.fight_rest, { tab = "resting", min = 5, max = 50,
    label = "Party Fight: Eat / Drink At Or Below %", visible_if = rest_on,
    tooltip = "While the party fights and nothing attacks you, eat / drink first when health or mana is at or under this (up to the lines above), then join the fight. Above it you join the fight at once." })
menu:adopt("slider_int", "auto_dungeon_healer_dps_mana", opt.healer_mana, { tab = "resting", min = 0, max = 100,
    label = "Healer: Damage Only Above Mana %",
    tooltip = "A healer casts damage spells only while its mana is above this; below it, mana is kept for healing." })
-- 0.64.0: the area-spell pull wait and Set Talents (rotation_options.lua) and Nova Packs: the Spells tab's Rotation group
encounter.rotation_options.adopt(menu, "spells", function() return current_class == 8 end)
menu:adopt("checkbox", "auto_dungeon_nova_packs", opt.nova_packs, { tab = "spells", label = "Nova Packs",
    visible_if = function() return current_class == 8 end,
    tooltip = "Mage: when the tank holds a pack of 2 or more enemies (all of them attacking the tank), run in until they are within Frost Nova range, cast Frost Nova, then stop and back away for 2.5 seconds with a jump, like the Zygor and Polestar Questing Mage (only when the ground behind you is safe and inside the party leash). Never used while any enemy near the pack is not on the tank or is crowd-controlled. Off by default." })
menu:adopt("checkbox", "auto_dungeon_priest_wand", opt.priest_wand, { tab = "spells",
    label = "Priest: Wand The Lowest-Health Enemy",
    tooltip = "On: a Priest shoots its wand (equipped, Shoot learned) at the lowest-health enemy of the fight whenever it is not needed for healing. Mages wand below 5% mana, also at the lowest-health enemy. Off: a Priest uses its damage spells." })
menu:adopt("checkbox", "auto_dungeon_avoid_enemy_players", opt.avoid_players, { tab = "navigation",
    label = "Avoid Enemy Faction Players",
    tooltip = "On: dungeon trips keep clear of players of the opposite faction that are in view when the walk starts (AXIOM avoid zones; a route that must pass still goes, as far from them as it can). Off: players of the opposite faction are ignored." })
menu:adopt("checkbox", "auto_dungeon_auto_reply", auto_reply_enabled, { tab = "party",
    label = "Auto Reply To Whispers",
    tooltip = "Automatically reply to incoming whispers using the response dictionary, with a 28 words-per-minute delay. Replies never offer to meet, group, or play together." })

-- 0.48.0: the Casting tab's tuning (defaults = 0.47.0's fixed values, so nothing changes until moved)
menu:adopt("slider_int", "auto_dungeon_tune_aoe_threat", opt.tune_aoe_threat, { tab = "spells", min = 50, max = 100,
    label = "Area Spells: Skip Enemies Above Threat %",
    tooltip = "An enemy the tank holds is not counted for an area spell while your threat on it is this close to pulling it (100 = the tank's). Lower = safer, fewer area spells." })
menu:adopt("checkbox", "auto_dungeon_tune_learn", opt.tune_learn, { tab = "spells",
    label = "Learn From Aggro Taken",
    tooltip = "When an area spell pulls one of the tank's enemies onto you within 3 seconds, the threat limit drops 10% and the pull delay grows 0.5 s for this session (never under 50% / over 4 s). Five clean area spells in a row step it back. The sliders are never changed; Reset Learned Values forgets it." })
menu:adopt("slider_int", "auto_dungeon_tune_forecast", opt.tune_forecast, { tab = "spells", min = 50, max = 100,
    label = "Defensives: React To Incoming Damage At %",
    tooltip = "A defensive is also used when the health forecast (incoming damage) falls under its health line times this %. 100 = as soon as the forecast crosses the line; lower = only for heavy incoming damage." })
menu:adopt("slider_int", "auto_dungeon_tune_kick_ms", opt.tune_kick_ms, { tab = "spells", min = 0, max = 1000,
    label = "Interrupts: Skip Casts Ending Within ms",
    tooltip = "A cast or channel with less time left than this is not interrupted (the interrupt would arrive too late)." })
menu:adopt("slider_int", "auto_dungeon_tune_kick_danger", opt.tune_kick_danger, { tab = "spells", min = 10, max = 90,
    label = "Interrupts: Spells On Allies Below Health % First",
    tooltip = "A spell aimed at a party member at or under this health is interrupted before the others." })
-- 0.78.0: the "Interrupts: Random Delay Into The Cast" box is gone - every interrupt goes at once (kick_due)
menu:adopt("checkbox", "auto_dungeon_mage_aoe_rank1", opt.mage_aoe_rank1, { tab = "spells",
    label = "Mana-Saving Spell Ranks (Mage)",
    visible_if = function() return current_class == 8 end,
    tooltip = "Mage: every damage and area spell picks its rank each cast: the top rank while your mana is above 25%, the cheapest rank that still kills a nearly dead target, and at 25% mana or less a lower rank for the most damage your mana can pay for - never below half your ranks. Off: always the highest learned rank. A Blizzard starts only when it can channel all 8 seconds: the tank stands still, nothing is attacking you, you stand outside the circle and within the tank's leash, and enough of the pack has health left. Off: the highest learned rank." })
menu:adopt("checkbox", "auto_dungeon_mage_poly", opt.mage_poly, { tab = "spells",
    label = "Polymorph Adds (Mage)",
    tooltip = "Keeps one Polymorph on an add the tank is not fighting: healers and casters first, then an enemy attacking a party member. Humanoids, beasts and critters only; never the tank's target, a skull / cross, a boss or an immune enemy; only with 2 or more enemies and no other crowd control up. Re-casts when it breaks. Area spells never hit it." })
menu:adopt("slider_int", "auto_dungeon_combat_leash_15", opt.combat_leash, { tab = "spells", min = 5, max = 30,
    label = "Positioning: Combat Leash To The Tank (yd)",
    tooltip = "In a fight a ranged or healer character stays within this many yards of the tank (it walks back 4 yd past it). Larger = Blizzard / Flamestrike from further back; smaller = tighter on the tank." })
menu:adopt("checkbox", "auto_dungeon_tune_focus_switch", opt.tune_focus_switch, { tab = "spells",
    label = "Switch Target When It Leaves The Fight",
    tooltip = "On: your target is dropped when it chases someone outside the party and the tank holds no threat on it. Off: it is kept until it dies." })

do
    local limits = { "#Area Spells", "auto_dungeon_tune_aoe_threat", "auto_dungeon_tune_learn",
        "#Defensives And Interrupts", "auto_dungeon_tune_forecast",
        "auto_dungeon_tune_kick_ms", "auto_dungeon_tune_kick_danger",
        "#Targeting", "auto_dungeon_tune_focus_switch", "auto_dungeon_priest_wand",
        "#Positioning", "auto_dungeon_combat_leash_15",
        "#Health And Resource Limits", "auto_dungeon_health_limit", "auto_dungeon_heal_limit", "auto_dungeon_hybrid_limit" }
    for _, row in ipairs(resource_limits) do limits[#limits + 1] = "auto_dungeon_min_" .. row[1] end
    limits[#limits + 1] = "#On-Use Items"
    for slot = 1, 19 do limits[#limits + 1] = "auto_dungeon_use_slot_" .. slot end
    -- 0.65.0: the old Combat tab's rows follow the Spells tab's own Rotation group
    local spell_rows = { "#Rotation", "auto_dungeon_adaptive", "auto_dungeon_active_racials",
        "auto_dungeon_mage_threat_delay", "auto_dungeon_nova_packs", "auto_dungeon_mage_set_talents", "auto_dungeon_mage_poly", "auto_dungeon_mage_aoe_rank1" }
    for _, id in ipairs(limits) do spell_rows[#spell_rows + 1] = id end
    menu:set_layout("spells", spell_rows)
    local settings_rows = {}
    for _, id in ipairs(limits) do settings_rows[id] = true end
    -- 0.53.0 (user: GUI refactor, user-friendly naming): the General tab in groups
    menu:set_layout("general", { "#Looting", "auto_dungeon_loot", "auto_dungeon_loot_need",
        "#Combat", "auto_dungeon_defend_self", "auto_dungeon_fight_back_outside", "auto_dungeon_smart_target",
        "auto_dungeon_cc_helper", "auto_dungeon_interrupts",
        "#Resting", "auto_dungeon_rest",
        "#Death And Danger", "auto_dungeon_death_run", "auto_dungeon_corpse_run", "auto_dungeon_flee" })
    menu:set_layout("party", { "#Following", "auto_dungeon_follow_dps", "auto_dungeon_follow_tank", "auto_dungeon_follow_names",
        "#Group", "auto_dungeon_accept_invites", "auto_dungeon_accept_lfg", "auto_dungeon_buff_party",
        "auto_dungeon_auto_reply" })
    -- 0.55.0 (user: "in the 'Combat' Tab only show the sliders for the player class"): every Combat tab row is
    -- shown only in its section (opt.combat_view) and, where it is class-bound, only for that class
    opt.combat_view = "spells"
    local heals = { [2] = true, [5] = true, [7] = true, [11] = true }       -- Paladin, Priest, Shaman, Druid
    local healer = function() return heals[current_class] == true end
    local class_only = {
        auto_dungeon_heal_limit = healer, auto_dungeon_hybrid_limit = healer,
        auto_dungeon_priest_wand = function() return current_class == 5 end,
    }
    for _, row in ipairs(resource_limits) do
        local index = row[2]
        class_only["auto_dungeon_min_" .. row[1]] = function() return encounter.uses_power(index) end
    end
    for id, record in pairs(menu.elements) do
        if record.tab == "spells" then
            local section = settings_rows[id] and "settings" or "spells"
            local previous, only = record.visible_if, class_only[id]
            record.visible_if = function()
                if opt.combat_view ~= section then return false end
                if only and only() ~= true then return false end
                return previous == nil or previous() == true
            end
        end
    end
    menu:set_layout("resting", { "#Eating And Drinking", "auto_dungeon_rest_eat_to", "auto_dungeon_rest_drink_to",
        "auto_dungeon_fight_rest_below", "auto_dungeon_healer_dps_mana", "#Consumables And Supplies", "auto_dungeon_healthstone", "auto_dungeon_flask",
        "auto_dungeon_supply_objects", "auto_dungeon_soulstone" })
end

-- ---------------------------------------------------------------------------
-- drawing helpers in the menu's theme (sizes follow mf_skin.theme_scale)
-- ---------------------------------------------------------------------------
local function T() return menu.theme end
local function text(win, x, y, col, s, size)
    s = tostring(s or "")
    if s == "" then return end
    local t = T()
    pcall(win.render_text_custom_size, win, t.font_small, vec2.new(x, y), col or t.text_primary,
        size or t.small_font_size, s)
end
local function text_w(win, s, size)
    local t = T()
    local ok, sz = pcall(win.get_text_size_custom, win, t.font_small, size or t.small_font_size, tostring(s or ""))
    return ok and sz and sz.x or #tostring(s or "") * 7
end
--- a value cut to width pixels
local function fit(win, s, width)
    s = tostring(s or ""):gsub("[\r\n\t]", " ")
    if text_w(win, s) <= width then return s end
    while #s > 0 and text_w(win, s .. "...") > width do
        local n = #s
        while n > 1 and s:byte(n) >= 128 and s:byte(n) < 192 do n = n - 1 end
        s = s:sub(1, n - 1)
    end
    return s .. "..."
end
--- a list / choice button in the menu's theme; true when clicked (render pass: defer actions)
local function choice(win, x, y, w, label, active, h)
    local t = T()
    h = h or t.button_height or 32
    local a, b = vec2.new(x, y), vec2.new(x + w, y + h)
    local hover = menu:rect_hovered(win, a, b)
    local fill = active and t.bg_tab_active or hover and t.bg_tab_hover or t.bg_tab
    local edge = active and t.accent or hover and t.border_header or t.border_panel
    win:render_rect_filled(a, b, fill, t.rounding)
    win:render_rect(a, b, edge, t.rounding, 1.0)
    local s = fit(win, label, w - 16)
    local ty = y + math.floor((h - t.small_font_size) * 0.5) - 1
    text(win, x + 8, ty, active and t.text_header or t.text_primary, s)
    menu:block_rect_drag(win, a, b)
    return menu:rect_clicked(win, a, b)
end
-- set_buffer is the text input's only setter (text_input:set does nothing)
local function set_text(element, value)
    pcall(function() element:set_buffer(value) end)
end

-- ---------------------------------------------------------------------------
-- run control
-- ---------------------------------------------------------------------------
local run = { started = nil }
-- The running pop-up, made like Zygor Forever's running window (gui.lua
-- mini_tick / draw_mini): a fresh window id (no stale saved position), its
-- size and zero padding forced every frame, and the main window hidden only
-- once the pop-up has really drawn - if it cannot draw, the main window stays
-- and the reason is logged, so there is always a window on screen.
pop.window:set_initial_size(vec2.new(350, 262))
pop.window:set_initial_position(vec2.new(80, 180))
pop.window:set_visibility(false)

-- 0.9.0: money gained while an action runs (loot and the group's share of it); money from
-- a merchant is not counted. core.inventory.get_gold answers copper.
function pop.track_money()
    local read = type(core.inventory) == "table" and core.inventory.get_gold or nil
    local ok, copper = pcall(read)
    if not ok or type(copper) ~= "number" or copper <= 0 then return end
    local busy = enabled:get_state() == true or dungeon_travel.active()
    if not busy then pop.money_last = nil return end
    -- 0.9.1: one count per dungeon run: entering another instance starts it again (a death
    -- run back into the same one keeps it)
    local kind = tostring(safe(core.get_instance_type) or ""):lower()
    if kind == "party" or kind == "raid" then
        local key = tostring(safe(core.get_map_id)) .. ":" .. tostring(safe(core.get_instance_id))
        if key ~= pop.run_key then pop.run_key, pop.looted, pop.money_last = key, 0, nil end
    end
    pop.looted = pop.looted or 0
    local count = type(core.game_ui) == "table" and core.game_ui.get_vendor_item_count or nil
    local seen, vendor = pcall(count)
    if pop.money_last and copper > pop.money_last and not (seen and type(vendor) == "number" and vendor > 0) then
        pop.looted = pop.looted + (copper - pop.money_last)
    end
    pop.money_last = copper
    local c = pop.looted or 0
    pop.money_text = string.format("%dg %ds %dc", math.floor(c / 10000), math.floor(c / 100) % 100, c % 100)
end

local function start_party_travel()
    dungeon_travel.goto_party(follow_names:get_text() or "")
end

local function start_run()
    -- 0.15.0: the main window opened from the pop-up - "Running" takes us back to it
    if pop.gui_open and (enabled:get_state() or dungeon_travel.active()) then pop.gui_open = false return end
    if enabled:get_state() and not paused then pop.on = true return end
    paused = false
    enabled:set(true)
end

local function toggle_pause()
    if not enabled:get_state() then return end
    paused = not paused
    if paused then
        encounter.rotation.reset()
        encounter.resting, encounter.rest_latched, encounter.opener = false, false, nil
        encounter.focus_unit = nil
        encounter.phase, encounter.pull_target = nil, nil
        nav.release()
    end
end

local function stop_run()
    encounter.rotation.reset()
    safe(opt.smart.release)
    encounter.resting, encounter.rest_latched, encounter.opener = false, false, nil
    encounter.recall_until = nil
    encounter.focus_unit = nil
    encounter.phase, encounter.pull_target = nil, nil
    encounter.last_tank = nil
    encounter.runner, encounter.flee_sample = nil, nil
    paused = false
    enabled:set(false)
    dungeon_travel.cancel()
    encounter.deaths.reset()
    encounter.corpse.reset()
    shutting_down = not nav.release()
    safe(movement_handler.unlock_look_at, movement_handler)
end

-- live status, refreshed on the update tick (drawing only reads strings)
local status = { state = "Stopped", action = "Stopped", following = "-", target = "-",
    health = "-", power = "-", power_name = "Power", role = "-", level = "-", elapsed = "00:00:00",
    hp = nil, pw = nil, at = 0 }
local power_rows = {
    { power_types and power_types.MANA or 0, "Mana" }, { power_types and power_types.RAGE or 1, "Rage" },
    { power_types and power_types.ENERGY or 3, "Energy" }, { power_types and power_types.RUNICPOWER or 6, "Runic power" },
}
local function refresh_status(now)
    if now < status.at then return end
    status.at = now + 0.25
    local me = safe(izi.me)
    status.hp = me and alive(me) and hp(me) or nil
    status.pw, status.power_name = nil, "Power"
    for _, row in ipairs(power_rows) do
        local max = unit(me, "get_max_power", row[1])
        if max and max > 0 then
            status.pw, status.power_name = (unit(me, "get_power", row[1]) or 0) / max, row[2]
            break
        end
    end
    status.health, status.power = activity.percent(status.hp), activity.percent(status.pw)
    pop.track_money()
    status.level = tostring(unit(me, "get_level") or "-")
    status.state = dungeon_travel.active() and "Traveling" or enabled:get_state() and (paused and "Paused" or "Running")
        or "Stopped"
    status.action = activity.text
    status.following = enabled:get_state() and activity.who(view.leader, view.leader_d2) or "-"
    status.target = view.target and (view.target .. "  " .. activity.percent(view.target_hp)) or "-"
    status.role = view.role or profiles.select(current_class, current_spec) or "-"
    status.elapsed = activity.clock(run.started and now - run.started or 0)
    safe(encounter.rotation_options.learn_talents, me, now)   -- Spells tab: Set Talents (Mage only)
end
local function state_colour()
    local t = T()
    return status.state == "Running" and t.text_on or status.state == "Stopped" and t.text_off or t.warning
end

menu:set_status({
    { label = "State", value = function() return status.state end, color = state_colour },
    { label = "Action", value = function() return status.action end },
    { label = "Following", value = function() return status.following end },
    { label = "Target", value = function() return status.target end },
    { label = "Looted", value = function() return pop.money_text or "0g 0s 0c" end },
    { label = "Role", value = function() return status.role end },
    { label = "Level", value = function() return status.level end },
    { label = "Run time", value = function() return status.elapsed end },
})
menu:set_actions({
    { label = "Start", style = "start", on_click = start_run },
    { label = "Pause", style = "pause", on_click = toggle_pause },
    { label = "Stop", style = "stop", on_click = stop_run },
})

-- ---------------------------------------------------------------------------
-- tab content (fn(win, x, y, w, h, menu) -> height used)
-- ---------------------------------------------------------------------------
local LINE = 24

menu:on_tab("general", function(win, x, y)
    local t = T()
    text(win, x + 4, y + 6, t.text_header, "Runs a dungeon beside your party")
    text(win, x + 4, y + 6 + LINE, t.text_secondary, "Follows the tank, fights its target, heals, loots and rests.")
    text(win, x + 4, y + 6 + LINE * 2, t.text_secondary, "Start opens a small status window; Stop there brings this one back.")
    return LINE * 3 + 12
end)

menu:on_tab_head("party", function(win, x, y, w)
    local bh = T().button_height or 32
    if menu:draw_launcher(win, x, y, math.floor(w * 0.5) - 4, bh, "Go To Party") then menu:defer(start_party_travel) end
    if dungeon_travel.active() and menu:draw_launcher(win, x + math.floor(w * 0.5) + 4, y, math.floor(w * 0.5) - 4, bh,
        "Stop Travel") then menu:defer(function() dungeon_travel.cancel("Travel stopped.") end) end
    return bh + 8
end)
menu:on_tab("party", function(win, x, y, w)
    local t = T()
    local bh, cols = t.button_height or 32, 2
    local cw = math.floor((w - 8) / cols)
    -- the one followed: the first name of the priority that is in the party
    local followed
    for wanted in (follow_names:get_text() or ""):gmatch("[^,;\n]+") do
        local key = wanted:match("^%s*(.-)%s*$"):lower()
        for _, name in ipairs(roster_names) do
            if not followed and name:lower() == key then followed = name end
        end
        if followed then break end
    end
    text(win, x + 4, y + 4, t.text_header, "Party members - click one to follow it")
    text(win, x + 4, y + 4 + LINE, followed and t.text_on or t.text_secondary,
        followed and ("Following: " .. followed) or "Following: the party's tank")
    local top = y + LINE * 2 + 12
    if #roster_names == 0 then text(win, x + 4, top, t.text_secondary, "No party members found.") end
    for i, name in ipairs(roster_names) do
        local cx = x + ((i - 1) % cols) * (cw + 8)
        local cy = top + math.floor((i - 1) / cols) * (bh + 12)
        local chosen = name == followed
        local role = (opt.roster_roles or {})[name] or "No role"
        if chosen then
            -- a pulsing glow round the followed player's button
            local pulse = 0.5 + 0.5 * math.sin((safe(core.time) or 0) * 4)
            for ring = 4, 1, -1 do
                local alpha = math.floor((36 + 60 * pulse) * (5 - ring) / 4)
                pcall(win.render_rect, win, vec2.new(cx - ring, cy - ring), vec2.new(cx + cw + ring, cy + bh + ring),
                    color.new(90, 230, 120, alpha), t.rounding, 2.0)
            end
        end
        if choice(win, cx, cy, cw, name .. "  -  " .. role, chosen) then
            menu:defer(function() set_text(follow_names, name) end)
        end
    end
    -- 0.21.0: the learned spells that can be cast on party members (the Buffs list picks which)
    local names = {}
    for _, row in ipairs(buff_spells.list or {}) do
        if row.party then names[#names + 1] = row.name end
    end
    local below = top - y + math.ceil(#roster_names / cols) * (bh + 12) + 8
    text(win, x + 4, y + below, t.text_header, "Spells you can cast on party members")
    text(win, x + 4, y + below + LINE, t.text_secondary,
        fit(win, #names > 0 and table.concat(names, ", ") or "None learned (open the Spells tab in game).", w - 8))
    return below + LINE * 2 + 8
end)

local selected_dungeon = nil
menu:on_tab("travel", function(win, x, y, w)
    local t = T()
    local bh = t.button_height or 32
    local cy = y
    local half = math.floor((w - 8) / 2)
    local picker_x = opt.queue_open and x or x + half + 8
    if choice(win, picker_x, cy, opt.queue_open and w or half, "Queue Dungeons (" .. opt.queue.count .. ")", opt.queue_open) then
        opt.queue_open = not opt.queue_open
    end
    if opt.queue_open then
        cy = cy + bh + 4
        text(win, x + 4, cy, t.text_secondary, "Queue role: " .. (opt.queue.role_names[opt.finder_role] or "Waiting for specialization"))
        cy = cy + LINE + 8
        for _, row in ipairs(opt.queue.catalog) do
            if choice(win, x, cy, w, row[2], opt.queue.selected[row[1]]) then
                local id = row[1]
                menu:defer(function() opt.queue.toggle(id) end)
            end
            cy = cy + bh + 4
        end
        return cy - y + 8
    end
    if menu:draw_launcher(win, x, cy, half, bh, "Save Current Position") then
        menu:defer(function()
            local pos = unit(safe(izi.me), "get_position")
            local map = safe(dungeon_travel.continent) or safe(core.get_map_id)
            if pos and map then set_text(entrance, string.format("%d, %.3f, %.3f, %.3f", map, pos.x, pos.y, pos.z)) end
        end)
    end
    if dungeon_travel.active() then
        cy = cy + bh + 4
        if menu:draw_launcher(win, x, cy, half, bh, "Stop Travel") then
            menu:defer(function() dungeon_travel.cancel("Travel stopped.") end)
        end
    end
    cy = cy + bh + 8
    text(win, x + 4, cy, t.text_header, fit(win, dungeon_travel.status ~= "" and dungeon_travel.status
        or "Choose a dungeon, then where to travel.", w - 8))
    cy = cy + LINE + 4
    if choice(win, x, cy, half, all_dungeons and "All dungeons" or "My level", all_dungeons) then
        menu:defer(function()
            all_dungeons = not all_dungeons
            dungeon_rows = dungeon_travel.for_level(dungeon_level, all_dungeons)
            selected_dungeon = nil
        end)
    end
    cy = cy + bh + 8
    if #dungeon_rows == 0 then
        text(win, x + 4, cy, t.text_secondary, "No dungeons in your level range.")
        cy = cy + LINE
    end
    for _, row in ipairs(dungeon_rows) do
        local label = string.format("%s  (%d-%d)", row[1], row[2], row[3])
        if choice(win, x, cy, w, label, selected_dungeon == row) then selected_dungeon = row end
        cy = cy + bh + 4
        if selected_dungeon == row then
            text(win, x + 16, cy + 2, t.text_secondary,
                dungeon_travel.has_world_entrance(row) and "World coordinates" or "Map pin, ground found by AXIOM")
            cy = cy + LINE
            local third = math.floor((w - 32) / 3)
            for i, pick in ipairs({ { "Entrance", "entrance" }, { "Repair vendor", "repair" },
                { "Flight master", "flight" } }) do
                if menu:draw_launcher(win, x + 16 + (i - 1) * (third + 4), cy, third - 4, bh, pick[1]) then
                    local chosen, action = row, pick[2]
                    menu:defer(function() dungeon_travel.start(chosen, action, travel_race) end)
                end
            end
            cy = cy + bh + 8
        end
    end
    return cy - y + 8
end)

local group, active_spell, dps_view = "melee", nil, "single"
-- the native text field a section migrates from, if any (rotation_lists.lua keeps
-- the draft cache itself; it does not hold dps_rotation / healing_rotation)
local function legacy_for(section, melee)
    return section == "healing" and healing_rotation
        or ((section == "melee" and melee or section == "ranged" and not melee) and dps_rotation or nil)
end
local function draft_for(key)
    local role = profiles.select(current_class, current_spec)
    return rotation_lists.draft(key, defaults, role == "melee" or role == "hybrid", legacy_for)
end
-- 0.55.0 (user: "Consolidate the 'Rotation' and Combat tabs"): the old Rotation tab is the Combat tab's
-- Rotation section (drawn by the Combat tab below); the Mage engine status moved to its Mage Engine section.
opt.draw_rotation = (function(win, x, y, w)
    local t = T()
    local bh = t.button_height or 32
    local panel_h = 0
    if not current_key then
        text(win, x + 4, y + 4, t.text_secondary, "Reading the spell book...")
        return panel_h + LINE + 8
    end
    local key = current_key
    local draft = draft_for(key)
    if not rotation_lists.viewed[key] then
        -- first visit for this character: open on the list its role actually uses (a Mage lands on Cast DPS)
        rotation_lists.viewed[key] = true
        group, active_spell, dps_view = "buffs", nil, "single"
    end
    -- 0.63.0: Melee DPS / Cast DPS / Healing are gone - the Spells tab's ticks and the engine's order replace them
    local groups = { { "Buffs", "buffs" } }
    if current_class == 7 then groups[#groups + 1] = { "Totems", "totems" } end
    if group ~= "buffs" and not (group == "totems" and current_class == 7) then group, active_spell = "buffs", nil end
    local half = math.floor((w - 8) / 2)
    local third = math.floor((w - 16) / 3)
    for i, row in ipairs(groups) do
        local col = (i - 1) % 3
        local row_y = y + math.floor((i - 1) / 3) * (bh + 6)
        if choice(win, x + col * (third + 8), row_y, third, row[1], group == row[2]) and group ~= row[2] then
            group, active_spell, dps_view = row[2], nil, "single"
        end
    end
    local cy = y + bh + 6
    local dps = rotation_lists.dps_lists[group]
    local buffs = group == "buffs"
    if dps then
        for i, view in ipairs({ "single", "multi" }) do
            local label = i == 1 and "Single Target" or "Multi-Target"
            if choice(win, x + (i - 1) * (half + 8), cy, half, label, dps_view == view) and dps_view ~= view then
                dps_view, active_spell = view, nil
            end
        end
        cy = cy + bh + 6
    end
    local hint = buffs and "Cast out of combat. One armor (or blessing) at a time: the first in the list."
        or dps and (dps_view == "multi"
            and "Area spells, used when several enemies are held. Only spells with a known area shape can be added."
            or "Spells for one enemy. The order is the preference.") or nil
    if hint then
        text(win, x + 4, cy, t.text_secondary, fit(win, hint, w - 8))
        cy = cy + LINE + 6
    end
    local section = dps and dps[dps_view] or group
    if not buffs then
        if menu:draw_launcher(win, x, cy, half, bh, "Default Order") then
            menu:defer(function()
                local ids = rotation_lists.default_list(section, defaults)
                rotation_lists.edit(draft, section, ids)
                active_spell = nil
            end)
        end
        cy = cy + bh + 6
    end

    local apply_label = buffs and "Set Buffs" or "Save Rotation"
    if menu:draw_launcher(win, x, cy, half, bh, apply_label) then
        menu:defer(function()
            if buffs then rotation_lists.save_buffs(key, draft)
            else rotation_lists.save_order(key, draft) end
        end)
    end
    if menu:draw_launcher(win, x + half + 8, cy, half, bh, "Revert Edits") then
        menu:defer(function()
            rotation_lists.revert(key, draft, buffs, defaults, legacy_for)
            active_spell = nil
        end)
    end
    local status
    if buffs then
        status = draft.buff_message or (draft.buffs_dirty and "Press Set buffs to apply your changes."
            or "Selected buffs are applied out of combat.")
    else
        status = draft.message or (draft.dirty and "Unsaved changes - press Save rotation to apply."
            or "Saved settings are used in combat.")
    end
    text(win, x + 4, cy + bh + 4, t.text_secondary, fit(win, status, w - 8))
    cy = cy + bh + LINE + 10

    local function label(id, prefix)
        local row = buffs and buff_spells[id] or selected_spells[id]
        local name = row and row.name or "Unavailable spell"
        return (prefix or "") .. name .. (row and row.label and row.label ~= row.name and " (Rank 1)" or "")
            .. (buffs and row and row.party and " [party]" or "")
    end
    local order = rotation_lists.normalize_rotation(section, draft[section])
    local heading = buffs and "Selected buffs" or section == "totems" and "Totem order" or "Cast order"
    text(win, x + 4, cy, t.text_header, heading)
    cy = cy + LINE + 2
    if #order == 0 then
        text(win, x + 4, cy, t.text_secondary, buffs and "No buffs selected." or "No spells in this order.")
        cy = cy + LINE
    end
    local index
    for i, id in ipairs(order) do
        if choice(win, x, cy, w, label(id, i .. ". "), active_spell == id) then active_spell = id end
        if id == active_spell then index = i end
        cy = cy + bh + 4
    end
    if index then
        local function change(step)
            menu:defer(function()
                local copy = {}
                for i, id in ipairs(order) do copy[i] = id end
                if step == 0 then table.remove(copy, index)
                else copy[index], copy[index + step] = copy[index + step], copy[index] end
                rotation_lists.edit(draft, section, copy)
            end)
        end
        if index > 1 and menu:draw_launcher(win, x, cy, third, bh, "Earlier") then change(-1) end
        if index < #order and menu:draw_launcher(win, x + third + 8, cy, third, bh, "Later") then change(1) end
        if menu:draw_launcher(win, x + (third + 8) * 2, cy, third, bh, "Remove") then change(0) end
        cy = cy + bh + 6
    end
    text(win, x + 4, cy, t.text_header, buffs and "Choose learned buffs" or "Known spells")
    cy = cy + LINE + 2
    local pool = buffs and buff_spells.list or selectable_spells
    local existing = {}
    for _, id in ipairs(order) do existing[id] = true end
    local n = 0
    for _, row in ipairs(pool or {}) do
        if not existing[row.id] and rotation_lists.valid_rotation_spell(section, row.id) then
            local cx = x + (n % 2) * (half + 8)
            local ry = cy + math.floor(n / 2) * (bh + 4)
            n = n + 1
            if choice(win, cx, ry, half, label(row.id), false) then
                active_spell = row.id
                menu:defer(function() rotation_lists.add(draft, section, order, row.id) end)
            end
        end
    end
    return panel_h + cy + math.ceil(n / 2) * (bh + 4) - y + 8
end)

-- 0.55.0 (user: "Consolidate the 'Rotation' and Combat tabs. Make the GUI less overwhelming"): the Combat tab
-- shows one section at a time, picked at its top - Rotation (the spell lists), Settings (limits, area spells,
-- interrupts, items) and, for a Mage, Mage Engine. The rows of the other sections are hidden (opt.combat_view).
function opt.combat_views()
    -- 0.63.0: the damage / healing order is the Spells tab's (automatic); this section keeps the party buffs and totems
    -- 0.65.0: shown on the Spells tab (the Combat tab was removed): the spell ticks first
    local views = { { "Spell List", "spells" }, { "Buffs & Totems", "rotation" }, { "Settings", "settings" } }
    return views
end
menu:on_tab_head("spells", function(win, x, y, w)
    local t = T()
    local bh = t.button_height or 32
    local width = (w or 600) - 8
    local views = opt.combat_views()
    local bw = math.floor((width - 8 * (#views - 1)) / #views)
    for i, view in ipairs(views) do
        if choice(win, x + (i - 1) * (bw + 8), y, bw, view[1], opt.combat_view == view[2]) then
            opt.combat_view = view[2]
        end
    end
    local used = bh + 10
    if opt.combat_view ~= "settings" then return used end
    -- 0.48.0: what the learning changed this session, and its Reset
    local values, status = encounter.tune_summary()
    local ty = y + used
    text(win, x + 4, ty + 2, t.text_header, "Area Spell Tuning")
    text(win, x + 4, ty + 2 + LINE, t.text_secondary, fit(win, values, width))
    text(win, x + 4, ty + 2 + LINE * 2, t.text_secondary, fit(win, status, width))
    if menu:draw_launcher(win, x, ty + 6 + LINE * 3, math.min(width, 260), bh, "Reset Learned Values") then
        menu:defer(function() encounter.tuning.reset() end)
    end
    return used + LINE * 3 + bh + 14
end)

-- the section's own drawing, under its rows: the spell lists, the engine status, or (Settings) the racials
menu:on_tab("spells", function(win, x, y, w)
    if opt.combat_view == "spells" then
        return opt.spells_tab.draw(win, x, y, w, { menu = menu, text = text, class_name = opt.CLASS_NAMES[current_class] })
    end
    if opt.combat_view == "rotation" then return opt.draw_rotation(win, x, y, w) end
    local t = T()
    local names = {}
    for _, row in ipairs(racials) do names[#names + 1] = row.name end
    text(win, x + 4, y + 2, t.text_header, "Racial abilities")
    text(win, x + 4, y + 2 + LINE, t.text_secondary,
        fit(win, #names > 0 and table.concat(names, ", ") or "None known for this character.", w - 8))
    text(win, x + 4, y + 2 + LINE * 2 + 4, t.text_header, "Equipped items with an on-use effect")
    if #equipped == 0 then
        text(win, x + 4, y + 2 + LINE * 3 + 4, t.text_secondary, "None found (open this tab in game).")
        return LINE * 4 + 8
    end
    return LINE * 3 + 10
end)

-- 0.63.0 (user: "Use the exact GUI layout and Spells tab with enable/disable checkboxes", as Zygor / Polestar
-- Questing): every known class spell and racial with its tick (spells_tab.lua); the engine orders them
opt.spells_tab.init({
    rotation = encounter.rotation,
    dir = type(MASTER_FARMER) == "table" and MASTER_FARMER.data_dir or nil,
    read_data_file = core.read_data_file, create_data_file = core.create_data_file,
    create_data_folder = core.create_data_folder, write_data_file = core.write_data_file,
    log_error = core.log_error,
})
opt.CLASS_NAMES = { "Warrior", "Paladin", "Hunter", "Rogue", "Priest", "Death Knight", "Shaman", "Mage", "Warlock",
    "Monk", "Druid" }
function opt.spells_refresh(now)
    local rot = encounter.rotation
    if type(rot.set_adaptive) == "function" then rot.set_adaptive(opt.adaptive:get_state() ~= false) end
    opt.spells_tab.refresh(safe(izi.me), now)
end

local picker, bag_items = nil, {}
local function open_items(field)
    picker, bag_items = field, {}
    local seen = {}
    for _, row in ipairs(safe(inventory.get_character_bag_slots, inventory) or {}) do
        local id = unit(row.item, "get_item_id")
        if id and id > 0 and not seen[id] then
            seen[id] = true
            bag_items[#bag_items + 1] = { id = id, name = unit(row.item, "get_name") or tostring(id) }
        end
    end
    table.sort(bag_items, function(a, b) return a.name == b.name and a.id < b.id or a.name < b.name end)
end
menu:on_tab_head("resting", function(win, x, y, w)   -- 0.48.0: was the Items tab
    local t = T()
    local bh = t.button_height or 32
    local half = math.floor((w - 8) / 2)
    if not picker then
        if menu:draw_launcher(win, x, y, half, bh, "Pick Healthstone") then
            menu:defer(function() open_items(healthstone) end)
        end
        if menu:draw_launcher(win, x + half + 8, y, half, bh, "Pick Flask") then
            menu:defer(function() open_items(flask) end)
        end
        return bh + 10
    end
    if menu:draw_launcher(win, x, y, half, bh, "Back") then menu:defer(function() picker = nil end) end
    local cy = y + bh + 8
    if #bag_items == 0 then text(win, x + 4, cy, t.text_secondary, "No bag items found.") cy = cy + LINE end
    for i, item in ipairs(bag_items) do
        local cx = x + ((i - 1) % 2) * (half + 8)
        local ry = cy + math.floor((i - 1) / 2) * (bh + 4)
        if choice(win, cx, ry, half, item.name .. " (" .. item.id .. ")", false) then
            local field = picker
            menu:defer(function()
                local aura = field == flask and (field:get_text() or ""):match("^%d+%s*[, ]%s*(%d+)$")
                set_text(field, tostring(item.id) .. (aura and ", " .. aura or ""))
                picker = nil
            end)
        end
    end
    return (cy - y) + math.ceil(#bag_items / 2) * (bh + 4) + 10
end)

menu:on_tab("resting", function(win, x, y)
    local t = T()
    text(win, x + 4, y + 4, t.text_header, "Eating and drinking")
    text(win, x + 4, y + 4 + LINE, t.text_secondary, "After a fight: loot, then under a line below rest until health and mana are 90%.")
    text(win, x + 4, y + 4 + LINE * 2, t.text_secondary, "Healers heal the group before they sit down.")
    return LINE * 3 + 12
end)

-- 0.13.0: Zygor Forever's Navigation tab - a button per destination; pressing one stops the
-- run and starts the trip (destinations.lua); the line below is the trip's status
menu:on_tab("navigation", function(win, x, y, w)
    local t = T()
    local dest = encounter.destinations
    local width = math.floor(((w or 600) - 34) / 2)
    for i, choice in ipairs(dest.choices) do
        local bx = x + 12 + ((i - 1) % 2) * (width + 10)
        local by = y + 10 + math.floor((i - 1) / 2) * 36
        if menu:draw_launcher(win, bx, by, width, 28, choice.label) then
            menu:defer(function()
                stop_run()
                dest.start(choice)
            end)
        end
    end
    local below = y + 10 + math.ceil(#dest.choices / 2) * 36 + 6
    text(win, x + 12, below, t.text_primary, dest.status)
    return below - y + LINE + 8
end)

-- ---------------------------------------------------------------------------
-- STATUS POP-UP: opens whenever an action starts (Start, Go To Party, a trip)
-- ---------------------------------------------------------------------------
-- 0.9.0 (user): a smaller pop-up without health / mana bars; "Status", "Role"; money looted
local POP_W, POP_H = 350, 296      -- 0.15.0: one more row (Open Main Window)
-- 0.9.4: see-through panel and buttons (the game shows behind them); text stays solid
pop.paint = {
    bg = color.new(12, 11, 19, 150), header = color.new(25, 23, 37, 175), border = color.new(187, 158, 246, 130),
    edge = color.new(187, 158, 246, 90),
    start = color.new(32, 118, 48, 165), start_hi = color.new(48, 150, 64, 210),
    stop = color.new(156, 36, 36, 165), stop_hi = color.new(190, 50, 50, 210),
    neutral = color.new(39, 34, 57, 160), neutral_hi = color.new(61, 47, 84, 210),
}
-- the coins of the game's MoneyFrame: fill and rim of gold, silver, copper
local COIN = {
    g = { color.new(255, 204, 26, 255), color.new(150, 110, 0, 255) },
    s = { color.new(205, 208, 214, 255), color.new(110, 114, 122, 255) },
    c = { color.new(214, 122, 62, 255), color.new(120, 62, 28, 255) },
}
local function draw_popup()
    local win = pop.window
    local t = T()
    local ok, screen = pcall(core.graphics.get_screen_size)
    local f = ok and screen and screen.y and screen.y > 0 and math.max(1, math.min(2, screen.y / 1080)) or 1
    local W, H = math.floor(POP_W * f), math.floor(POP_H * f)
    if not pop.shown then
        win:set_visibility(true)
        pop.shown = true
    end
    pcall(function() win:force_window_size(vec2.new(W, H)) end)
    pcall(function() win:set_next_window_padding(vec2.new(0, 0)) end)
    -- keep it on the screen (a saved position from another resolution). Only once the window has
    -- been begun: asked before that, the host warns "Get Window Pos ... Does NOT Exist" (log 12-05)
    local where = pop.begun and safe(function() return win:get_position() end) or nil
    if ok and screen and where and screen.x and screen.x > 0 then
        local x = math.max(8, math.min(where.x, screen.x - W - 8))
        local y = math.max(8, math.min(where.y, screen.y - H - 8))
        if x ~= where.x or y ~= where.y then pcall(function() win:force_next_begin_window_pos(vec2.new(x, y)) end)
        else pcall(function() win:stop_forcing_position() end) end
    end
    local drawn = false
    local function S(v) return math.floor(v * f + 0.5) end
    local size = S(16)
    local act_stop, act_pause, act_gui = false, false, false
    local function measure(value)
        local ok, v = pcall(win.get_text_size_custom, win, t.font_small, size, value)
        return ok and v and v.x or #value * 7
    end
    local function put(x, y, colour, value)
        pcall(win.render_text_custom_size, win, t.font_small, vec2.new(x, y), colour, size, value)
    end
    local function button(label, x, y, w, style)
        local a, b = vec2.new(S(x), S(y)), vec2.new(S(x + w), S(y + 27))
        local hover = win:is_mouse_hovering_rect(a, b) == true
        local paint = pop.paint
        local fill = style == "stop" and (hover and paint.stop_hi or paint.stop)
            or style == "start" and (hover and paint.start_hi or paint.start)
            or (hover and paint.neutral_hi or paint.neutral)
        win:render_rect_filled(a, b, fill, t.rounding)
        win:render_rect(a, b, style == "stop" and t.danger or style == "start" and t.success or paint.edge, t.rounding, 1)
        put(math.floor((a.x + b.x - measure(label)) / 2), S(y + 5), t.text_primary, label)
        pcall(win.is_mouse_hovering_rect_block_movement, win, a, b)
        return win:is_rect_clicked(a, b) == true
    end
    local function popup_fit(value, width)
        value = tostring(value or "-")
        if measure(value) <= width then return value end
        while #value > 0 and measure(value .. "...") > width do
            local n = #value
            while n > 1 and value:byte(n) >= 128 and value:byte(n) < 192 do n = n - 1 end   -- whole UTF-8 characters
            value = value:sub(1, n - 1)
        end
        return value .. "..."
    end
    local function line(y, name, value)
        put(S(14), S(y), t.text_secondary, name)
        put(S(100), S(y), t.text_primary, popup_fit(value, S(POP_W - 112)))
    end
    local roles = { melee = "Damage (melee)", ranged = "Damage (ranged)", healer = "Healer", hybrid = "Damage and healing" }
    -- money looted this dungeon run, shown as the bag's MoneyFrame shows it: right-aligned
    -- amounts, each followed by its coin; leading zero denominations are hidden
    local function coins(y)
        put(S(14), S(y), t.text_secondary, "Looted")
        local copper = pop.looted or 0
        local gold, silver = math.floor(copper / 10000), math.floor(copper / 100) % 100
        local parts = { { copper % 100, "c" } }
        if gold > 0 or silver > 0 then parts[#parts + 1] = { silver, "s" } end
        if gold > 0 then parts[#parts + 1] = { gold, "g" } end
        local x, radius = S(POP_W - 14), S(7)
        for _, part in ipairs(parts) do
            local value = tostring(part[1])
            local centre = vec2.new(x - radius, S(y + 9))
            pcall(win.render_circle_filled, win, centre, radius, COIN[part[2]][1])
            pcall(win.render_circle, win, centre, radius, COIN[part[2]][2], 1.5)
            x = x - radius * 2 - S(3) - measure(value)
            put(x, S(y), t.text_primary, value)
            x = x - S(10)
        end
    end
    win:begin(window_enums.window_resizing_flags.NO_RESIZE, false, pop.paint.bg, pop.paint.border,
            window_enums.window_cross_visuals.NO_CROSS, function()
                drawn = true
                pop.begun = true
                win:render_rect_filled(vec2.new(0, 0), vec2.new(W, S(34)), pop.paint.header, 0)
                win:render_rect_filled(vec2.new(0, S(33)), vec2.new(W, S(34)), pop.paint.border, 0)
                put(S(14), S(9), t.text_header, "Auto Dungeon")
                put(S(190), S(9), state_colour(), status.state)
                if button("X", POP_W - 36, 4, 30, "stop") then act_stop = true end
                line(42, "Status", status.action)
                line(66, "Following", status.following)
                line(90, "Target", status.target)
                line(114, "Role", (roles[status.role] or status.role) .. "  -  " .. status.level)
                line(138, "Running", status.elapsed)
                coins(164)
                local rolls = opt.loot_roll:get_state() == true
                if button(rolls and "Auto Loot Rolls: On" or "Auto Loot Rolls: Off", 14, 192, POP_W - 28,
                    rolls and "start" or nil) then
                    menu:defer(function() opt.loot_roll:set(not rolls) end)
                end
                -- 0.15.0 (user: "a button to open the main GUI without stopping it")
                if button("Open Main Window", 14, 226, POP_W - 28) then act_gui = true end
                local bw = (POP_W - 36) / 2
                if enabled:get_state() and button(paused and "Resume" or "Pause", 14, 260, bw) then act_pause = true end
                if button("Stop", 22 + bw, 260, bw, "stop") then act_stop = true end
            end)
    if act_stop then menu:defer(stop_run)
    elseif act_pause then menu:defer(toggle_pause)
    elseif act_gui then menu:defer(function() pop.gui_open = true end) end
    return drawn
end

local function hide_popup()
    if pop.shown then
        pcall(pop.window.set_visibility, pop.window, false)
        pop.shown = false
    end
    if pop.hid_main then
        menu:set_visible(true)
        pop.hid_main = false
    end
end

--- Render pass: the pop-up while it is on; true when it has the screen.
local function popup_tick()
    if not pop.on or closing then hide_popup() return false end
    local ok, drawn = pcall(draw_popup)
    if ok and drawn then
        pop.error = nil
        if not pop.hid_main then
            menu:set_visible(false)
            pop.hid_main = true
        end
        return true
    end
    hide_popup()
    local why = ok and "the window did not open" or tostring(drawn)
    if pop.error ~= why then
        pop.error = why
        note("popup", "Status pop-up could not be drawn (" .. why .. ") - showing the main window instead.")
    end
    return false
end

-- 0.13.0: the Navigation tab's trip window (Zygor Forever's travel pop-up): destination,
-- distance left, estimated arrival, status, and Stop travel / Close. Its own window, drawn
-- only while destinations.lua shows it; kept on the screen.
function pop.nav_clock(sec)
    sec = math.max(0, math.floor(sec))
    return string.format("%02d:%02d:%02d", math.floor(sec / 3600), math.floor(sec / 60) % 60, sec % 60)
end
function pop.draw_nav()
    local dest = encounter.destinations
    local popup = dest.popup
    if not popup.visible then
        if pop.nav_window and pop.nav_shown then
            pcall(pop.nav_window.set_visibility, pop.nav_window, false)
            pop.nav_shown = false
        end
        return
    end
    if not pop.nav_window then
        pop.nav_window = core.menu.window("auto_dungeon_navigation_progress")
        pcall(function() pop.nav_window:set_initial_size(vec2.new(294, 130)) end)
        pcall(function() pop.nav_window:set_initial_position(vec2.new(80, 180)) end)
    end
    local win, t = pop.nav_window, T()
    if not pop.nav_shown then pcall(win.set_visibility, win, true) pop.nav_shown = true end
    pcall(function() win:force_window_size(vec2.new(294, 130)) end)
    local ok, screen = pcall(core.graphics.get_screen_size)
    local where = pop.nav_begun and safe(function() return win:get_position() end) or nil   -- begun first (log 12-05)
    if ok and screen and where and screen.x and screen.x > 0 then
        local x = math.max(8, math.min(where.x, screen.x - 302))
        local y = math.max(8, math.min(where.y, screen.y - 138))
        if x ~= where.x or y ~= where.y then pcall(function() win:force_next_begin_window_pos(vec2.new(x, y)) end)
        else pcall(function() win:stop_forcing_position() end) end
    end
    local pressed = false
    win:begin(window_enums.window_resizing_flags.NO_RESIZE, false, pop.paint.bg, pop.paint.border,
        window_enums.window_cross_visuals.NO_CROSS, function()
            pop.nav_begun = true
            text(win, 12, 9, t.text_header, fit(win, popup.title or "", 270))
            local remaining = popup.distance and string.format("%.0f yd", popup.distance) or "--"
            text(win, 12, 33, t.text_primary, (popup.distance_label or "Distance left") .. ": " .. remaining)
            text(win, 12, 54, t.text_primary, "Est. arrival: " .. (popup.eta and pop.nav_clock(math.ceil(popup.eta)) or "--"))
            text(win, 12, 75, t.text_secondary, fit(win, dest.status, 270))
            pressed = menu:draw_launcher(win, 12, 96, 270, 25, popup.active and "Stop Travel" or "Close") == true
        end)
    if pressed then
        menu:defer(function()
            if popup.active then dest.cancel() end
            popup.visible = false
        end)
    end
end

-- An action starting opens the pop-up; the run ending brings the window back.
local was_busy = false
local function update_windows(now)
    local busy = enabled:get_state() == true or dungeon_travel.active()
    if busy and not was_busy then
        pop.money_last = nil
        run.started = now
        pop.on = true
    elseif not busy and was_busy then
        run.started = nil
        pop.on = false
    end
    if not busy then pop.gui_open = false end
    pop.on = busy and not pop.gui_open             -- 0.15.0: the main window is open instead
    was_busy = busy
end

-- the on-use item rows carry the item's name
local gear_at = 0
local function refresh_gear_labels(now)
    if now < gear_at then return end
    gear_at = now + 1
    for _, item in ipairs(equipped) do
        local record = menu.elements["auto_dungeon_use_slot_" .. item.slot]
        if record then
            local slot = item.slot == 13 and "Trinket 1" or item.slot == 14 and "Trinket 2" or ("Slot " .. item.slot)
            record.label = slot .. ": " .. tostring(item.name)
        end
    end
end

core.register_on_render_callback(function()
    safe(movement_handler.on_render, movement_handler)
    safe(encounter.draw_corpse)
end)

core.register_on_render_window_callback(function()
    if closing then return end
    opt.fields.drawn()
    local nav_ok, nav_err = pcall(pop.draw_nav)          -- 0.13.0: Navigation tab trip window
    if not nav_ok then note("navpop", "Navigation window draw failed: " .. tostring(nav_err)) end
    if popup_tick() then return end
    local started = enabled:get_state() == true and not paused
    local start_btn, pause_btn = menu.actions[1], menu.actions[2]
    if start_btn then start_btn.label = started and "Running" or "Start" end
    if pause_btn then pause_btn.label = paused and "Resume" or "Pause" end
    menu.width, menu.height = WIN_W, WIN_H          -- 0.48.0: the framework fits it (fit_to_screen)
    local ok, err = pcall(menu.draw, menu)
    if not ok then note("gui", "GUI draw failed: " .. tostring(err)) end
end)

local function resting_mover(spot)
    local ctx = encounter.rest_context
    if not ctx or not spot or not ctx.safe_point(spot.x, spot.y, spot.z) then return false end
    -- 0.67.0 (audit N3): a context older than a second is not this tick's - no walk from a stale place / clock
    local now = core.time()
    if now - (ctx.now or 0) > 1 then return false end
    return nav.move(ctx.origin, spot, ctx.safe_point, now, ctx.key, core.time, world) == true
end
encounter.rotation.set_mover(resting_mover)

-- 0.54.0 NOVA PACKS (nova_pack.lua decides; this carries it out): run into Frost Nova range of the pack the
-- tank holds, Frost Nova, then walk back out with a jump. AXIOM walks (nav.follow, a chase walk so short steps
-- are allowed and the engine never releases it), the jump is core.input.jump (live stub, core.lua 4856).
encounter.nova_pack = require("nova_pack")
-- 0.67.0 (Phase 7): Polymorph on an add (mage_poly.lua decides; update() calls it after the interrupts)
encounter.poly = require("mage_poly").new({
    unit = unit, alive = alive, izi = izi, clock = core.time,
    controlled = function(u) return encounter.controlled(u) end,
    is_boss = function(u) return encounter.is_boss(u) end,
    cast = function(ids, target, me, now) return cast(ids, target, me, now) end,
    report = function(message) note("poly", message) end,
})
encounter.engagement = require("engagement")
function encounter.nova_packs_tick(me, tank, origin, pack, safe_point, now)
    return encounter.nova_pack.tick({
        me = me, tank = tank, origin = origin, now = now, enemies = pack, unit = unit, alive = alive,
        controlled = encounter.controlled, tank_attacking = encounter.engagement.tank_attacking, safe_point = safe_point,
        in_leash = function(p)
            local there = unit(tank, "get_position")
            return there ~= nil and distance(p, there) <= encounter.COMBAT_LEASH_YD ^ 2
        end,
        -- 0.67.0 (audit T1): the back-off out of the pack may go past the combat leash by its slack + NOVA_BACK_EXTRA_YD
        back_leash = function(p)
            local there = unit(tank, "get_position")
            return there ~= nil and distance(p, there)
                <= (encounter.COMBAT_LEASH_YD + encounter.LEASH_SLACK_YD + encounter.NOVA_BACK_EXTRA_YD) ^ 2
        end,
        -- 0.67.0 (audit S3): nothing crowd-controlled and nothing the party has not engaged within Frost Nova's reach
        nova_clear = function(at)
            for _, other in ipairs(safe(izi.enemies, 14) or {}) do
                local pos = alive(other) and unit(other, "get_position")
                if pos and distance(at, pos) <= 11 ^ 2 and (encounter.controlled(other)
                    or not (encounter.engagement.tank_attacking(tank, other)
                        or encounter.engagement.party_engaged(other, encounter.member_ids or {}))) then
                    return false
                end
            end
            return true
        end,
        nova = function()
            for _, id in ipairs(encounter.nova_pack.NOVA_IDS) do
                local spell = safe(izi.spell, id)
                if spell and eligible(spell, me, true) then return spell, id end
            end
        end,
        cast = function(spell, id) return opt.casting.target(spell, id, me, "Frost Nova") and true or false end,
        walk = function(goal, valid)
            -- 0.83.0 (follow audit F1): our own follow walk is re-aimed into the approach (nav.follow re-aims a follow
            -- walk, AXIOM move_to "a new place does not stop the walk"); only another kind of walk of ours is stopped
            -- first. Stopping the follow walk each tick sent a stop every 0.25 s while AXIOM read "navigating".
            if not nav.chasing() and not nav.following() and (nav.owns_movement() or nav.movement_pending())
                and not nav.release() then return false end
            local ok = nav.follow(origin, vec3.new(goal.x, goal.y, goal.z), safe_point, now, valid, true)
            return ok
        end,
        release = function() return nav.release() end,
        moving = function() return unit(me, "is_moving") == true end,
        jump = function() safe(core.input.jump) end,
        -- 0.56.0: the Zygor / Polestar Frost Nova backpedal - keys only once our walk is idle and we stand still
        idle = function()
            return not nav.owns_movement() and not nav.movement_pending() and unit(me, "is_moving") == false
        end,
        back_start = function() safe(core.input.move_backward_start) end,
        line_clear = function(spot) return nav.line_clear(vec3.new(spot.x, spot.y, spot.z)) end,   -- 0.64.0: no wall behind
        back_stop = encounter.nova_back_stop,
        may_retreat = function() return encounter.mage_may_retreat(me) end,      -- 0.80.0
    })
end
function encounter.nova_back_stop() safe(core.input.move_backward_stop) end
encounter.NOVA_BACK_EXTRA_YD = 4   -- 0.67.0: how far past leash + slack the Nova Packs back-off may end
--- Nova Packs off, or not in a fight: a pass under way is dropped (our walk released, the backward key let go).
function encounter.nova_packs_stop()
    if encounter.nova_pack.active() then
        if not encounter.nova_pack.backpedaling() then nav.release() end
        encounter.nova_pack.halt(encounter.nova_back_stop)
    end
end

-- 0.56.0 CAST VIEW (cast_view.lua decides): no cast attempt at a unit out of sight (the AXIOM line-of-sight
-- walk runs instead) or after three refused sends, and a walk is stopped for a cast only in range and in sight.
-- Line of sight: spell_helper:is_spell_in_line_of_sight(spell_id, caster, target) (live stub
-- common/utility/spell_helper.lua 32), the call mage_cast.lua already makes for cones.
encounter.cast_view = require("cast_view")
opt.VIEW_PROBE_ID = 5019              -- Shoot: a ranged spell every class has, for a sight read with no spell yet
-- 0.57.0: the helper itself is handed over; cast_view runs its full check sequence (see cast_view.lua)
encounter.cast_view.bind({ helper = function()
    if opt.view_helper == nil then
        local ok, h = pcall(require, "common/utility/spell_helper")
        opt.view_helper = ok and type(h) == "table" and h or false
    end
    return opt.view_helper or nil
end })
--- The unit's GUID, nil for ourselves (a self cast needs no sight) or an unreadable unit.
function opt.view_guid(me, target)
    local guid = unit(target, "get_guid")
    if guid == nil or guid == unit(me, "get_guid") then return nil end
    return guid
end
function opt.view_try(me, target, id, now)
    return encounter.cast_view.may_try(opt.view_guid(me, target), me, target, id, now or core.time())
end
--- Counts a refused send (cast_view backoff); returns `sent` so it can sit in a condition.
function opt.view_sent(me, target, now, sent)
    local guid = opt.view_guid(me, target)
    if sent then encounter.cast_view.sent(guid) else encounter.cast_view.failed(guid, now or core.time()) end
    return sent
end
function opt.view_stop(me, target, spell, id, now)
    local guid = opt.view_guid(me, target)
    if guid == nil then return true end
    local here, there = unit(me, "get_position"), unit(target, "get_position")
    if not here or not there then return false end
    local okx, max = pcall(function() return tonumber(spell.maximum_range) end)
    local okn, min = pcall(function() return tonumber(spell.minimum_range) end)
    max, min = okx and max or nil, okn and min or nil
    if max and max <= 6 then max = nil end                  -- melee reach: IZI's range check decides
    local ok, why = encounter.cast_view.may_stop(guid, me, target, id, now or core.time(), math.sqrt(distance(here, there)),
        max, min, here, there)
    if not ok and why then note("cast_view", "walk kept for spell " .. tostring(id) .. ": " .. tostring(why)) end
    return ok == true
end
--- 0.57.0: a ground cast at `point` (the engine's Blizzard / Flamestrike): sight and castability at the point.
function opt.view_point(me, target, id, point)
    if not point then return true end
    local ok = encounter.cast_view.point_ready(id, me, target, point)
    return ok ~= false
end
--- 0.57.0: the range the positioning walk aims inside - the spell's own range while a recent cast at this
--- unit was refused for range (cast_view need), else `maximum` (the role's spacing).
--- 0.76.0 (user 2026-12-12: "Ensure player is in range to cast spells when a spell is attempting to be cast"): a cast
--- attempt sent nothing. When the target stands beyond the range of EVERY learned, off-cooldown spell that was offered
--- (the longest one decides - a shorter spell never pulls us in while a longer one could be cast), the need is kept in
--- cast_view for NEED_S: opt.view_max then hands that range (less RANGE_MARGIN_YD) to encounter.position, which walks
--- in (AXIOM, inside the tank leash). Returns the range walked in for, or nil. range.need logged once per target/range.
function opt.range_short(me, target, ids, now)
    if type(ids) ~= "table" or #ids == 0 or not alive(target) then return nil end
    local here, there, guid = unit(me, "get_position"), unit(target, "get_position"), unit(target, "get_guid")
    if not here or not there or not guid or guid == unit(me, "get_guid") then return nil end
    local longest, spell_id
    for _, id in ipairs(ids) do
        local spell = safe(izi.spell, id)
        if spell and safe(spell.is_learned, spell) == true and safe(spell.cooldown_up, spell) ~= false then
            local okx, max = pcall(function() return tonumber(spell.maximum_range) end)
            if okx and max and max > 6 and max > (longest or 0) then longest, spell_id = max, id end
        end
    end
    if not longest then return nil end
    local yards = math.sqrt(distance(here, there))
    local margin = encounter.cast_view.RANGE_MARGIN_YD or 2
    if yards <= longest - margin then return nil end
    encounter.cast_view.need(guid, "range", longest - margin, now)
    local mark = guid .. ":" .. longest
    if opt.range_logged ~= mark then
        opt.range_logged = mark
        safe(encounter.log_event, "range.need", { spell = spell_id, target = unit(target, "get_name"),
            yd = math.floor(yards * 10 + 0.5) / 10, range = longest })
    end
    return longest
end

function opt.view_max(me, target, maximum, now)
    local reason, max = encounter.cast_view.needed(opt.view_guid(me, target), now or core.time())
    if reason == "range" and type(max) == "number" and max > 6 and max < maximum then return max end
    return maximum
end

-- 0.24.0: what the Mage engine gets from the product (mage_wire.lua passes these on). Its walk
-- releases go through navigation.lua (only a walk of ours); escape / kite walks are never released.
encounter.rotation_options.init({
    report = function(message) safe(core.log_error, message) safe(opt.log.line, "error", message) end,
    log = function(message) safe(core.log, message) safe(opt.log.line, "act", message) end,
})

core.register_on_update_callback(function()
    local now = core.time()
    if closing then
        menu:set_visible(false)
        pcall(pop.window.set_visibility, pop.window, false)
        if MASTER_FARMER and type(MASTER_FARMER.close) == "function" then MASTER_FARMER.close() end
        return
    end
    safe(auto_reply.tick)
    menu:run_deferred()
    opt.fields.tick()
    tab = menu:active_tab() or "general"
    update_windows(now)
    safe(opt.spells_refresh, now)                -- 0.63.0: the Spells tab rows, read on the update tick
    safe(update)
    safe(answer_prompts, now)
    safe(encounter.destinations.tick)            -- 0.13.0: Navigation tab trips
    safe(encounter.kick_filter_tick, now, enabled:get_state() == true and not paused)
    refresh_status(now)
    refresh_gear_labels(now)
    safe(opt.log.tick)                           -- 0.59.0: rate line + buffered write
end)

return {
    on_unload = function()
        opt.fields.tick(true)
        safe(auto_reply.clear)
        -- audit D7: leave nothing of ours running - rotation / rest latches,
        -- auto-attack, our walk, listeners, the facing lock
        safe(encounter.rotation.reset)
        safe(encounter.nova_packs_stop)             -- 0.56.0: the Nova Packs backward key let go
        encounter.resting, encounter.rest_latched, encounter.opener = false, false, nil
        safe(native("input", "stop_attack"))
        enabled:set(false)
        menu:set_visible(false)
        pcall(pop.window.set_visibility, pop.window, false)
        dungeon_travel.cancel()
        safe(opt.smart.release)
        nav.release(true)                         -- 0.59.0: the unload stop is never held by the send guard
        nav.stop_listening()
        safe(encounter.kick_filter_release)        -- 0.12.0: our Universal Kicks filter only
        safe(encounter.destinations.cancel)        -- 0.13.0: our Navigation tab trip
        safe(movement_handler.unlock_look_at, movement_handler)
        safe(opt.log.stop, "(unloaded)")             -- 0.59.0: a file without this line ended with the game
    end,
}
