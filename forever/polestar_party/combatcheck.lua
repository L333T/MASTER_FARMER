-- ============================================================================
-- Master Farmer - Polestar Questing
-- combatcheck.lua - time to death, crowd control, immunities, facing
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: 1.16.0
-- ============================================================================
-- 1.16.0 (improvements 7, 9 and 10 of the API-dump review; ported from
-- an older quest product 4.14.0). The izi unit
-- extensions (.api common/izi_sdk.lua), every call pcall-guarded; an answer
-- of the wrong type is "unknown" (nil) and the caller keeps its old way.
--
--   TIME TO DEATH (7)   unit:has_time_to_die_data() must be true (false =
--                       time_to_die answers its 1.1 "no data" value), then
--                       unit:time_to_die() / get_time_to_death(). Out of
--                       (0, 600) s: unknown.
--   CROWD CONTROL (9)   unit:is_cc_weak()      CC that breaks on damage (a
--                                              sheep, a sap, a gouge)
--                       unit:is_cc_immune()    immune to crowd control
--                       unit:is_slowed(0.3)    slowed by 30 %+
--                       unit:is_rooted() / is_stunned()
--                       unit:is_slow_immune()
--   FACING (10)         player:is_looking_at_unit(unit, FACE_ANGLE)
--   APPROACH (10)       unit:is_moving_towards_me(player)
-- Answers are cached per unit for CACHE_S (one tick's worth of calls).
-- ============================================================================

local CK = {}

CK.FACE_ANGLE = 90          -- degrees off the facing still "in front"
CK.SLOW_PCT = 0.3           -- is_slowed threshold (0.3 = slowed 30 %+)
CK.TTD_MAX = 600
local CACHE_S = 0.2

local cache = {}            -- [guid .. key] = { t, v }
local cache_n = 0

local function now()
    local ok, izi = pcall(require, "common/izi_sdk")
    if ok and type(izi) == "table" and type(izi.now) == "function" then
        local okn, t = pcall(izi.now)
        if okn and type(t) == "number" then return t end
    end
    return 0
end

local function guid(u)
    if not u then return nil end
    local ok, g = pcall(u.get_guid, u)
    if ok and g ~= nil then return tostring(g) end
    return nil
end

--- unit:<name>(...) -> its first answer, or nil when the method is missing
--- or errors.
local function ask(u, name, ...)
    if not u then return nil end
    local f = u[name]
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, u, ...)
    if ok then return v end
    return nil
end

local function cached(u, key, fn)
    local g = guid(u)
    local t = now()
    local k = g and (g .. key) or nil
    local e = k and cache[k] or nil
    if e and (t - e.t) < CACHE_S then return e.v end
    local v = fn()
    if k then
        if not cache[k] then
            cache_n = cache_n + 1
            if cache_n > 256 then cache, cache_n = {}, 1 end
        end
        cache[k] = { t = t, v = v }
    end
    return v
end

local function bool(v) if type(v) == "boolean" then return v end return nil end

-- ---------------------------------------------------------------------------
-- time to death
-- ---------------------------------------------------------------------------
--- Seconds until `u` dies at the current damage rate, or nil (no data).
function CK.ttd(u)
    return cached(u, ":ttd", function()
        if ask(u, "has_time_to_die_data") ~= true then return nil end
        local v = tonumber(ask(u, "time_to_die"))
        if not v then v = tonumber(ask(u, "get_time_to_death")) end
        if not v or v ~= v or v <= 0 or v >= CK.TTD_MAX then return nil end
        return v
    end)
end

--- True when `u` is forecast to die within `secs`; false / nil otherwise.
function CK.dies_within(u, secs)
    local v = CK.ttd(u)
    if not v or type(secs) ~= "number" then return nil end
    return v <= secs
end

-- ---------------------------------------------------------------------------
-- crowd control and immunities
-- ---------------------------------------------------------------------------
-- 0.1.77: is_cc_weak(0) - a sheep about to expire still breaks (IZI default min_remaining_ms is 500)
function CK.weak_cc(u) return cached(u, ":wcc", function() return bool(ask(u, "is_cc_weak", 0)) end) end
--- Immune to crowd control of `mask` (enums.cc_flags; nil = CC.ANY); first result of is_cc_immune only.
function CK.cc_immune(u, mask)
    if type(mask) ~= "number" then return cached(u, ":cci", function() return bool(ask(u, "is_cc_immune")) end) end
    return cached(u, ":cci" .. mask, function() return bool(ask(u, "is_cc_immune", mask)) end)
end
function CK.slow_immune(u) return cached(u, ":sli", function() return bool(ask(u, "is_slow_immune")) end) end
function CK.slowed(u) return cached(u, ":slw", function() return bool(ask(u, "is_slowed", CK.SLOW_PCT)) end) end

-- 2026-12-05 (izi_spell audit): every cast goes out through the core API (the Slave Pens correction), so the immunity
-- check inside izi's cast_safe never runs. Its rules are asked here instead (izi_sdk.lua cast_opts, IMMUNITY CHECK
-- BEHAVIOR): a mob the combat log has seen IMMUNE to everything (common/utility/pve_immunity is_untouchable), and the
-- spell's own school - pure Physical asks the DMG.PHYSICAL immunity, pure magic (Fire / Nature / Frost / Shadow /
-- Arcane, with no Physical or Holy part) asks DMG.MAGICAL; Holy and mixed schools are not judged.
local pve_mod = nil
function CK.untouchable(u)
    if pve_mod == nil then
        local ok, m = pcall(require, "common/utility/pve_immunity")
        pve_mod = (ok and type(m) == "table" and type(m.is_untouchable) == "function") and m or false
    end
    if not pve_mod or not u then return nil end
    return cached(u, ":unt", function()
        local ok, v = pcall(pve_mod.is_untouchable, u)
        if ok then return bool(v) end
        return nil
    end)
end

local kind_of = {}          -- spell id -> "PHYSICAL" | "MAGICAL" | false (not judged)
local MAGIC = { "Fire", "Nature", "Frost", "Shadow", "Arcane" }
--- "PHYSICAL", "MAGICAL" or nil: the damage kind izi would check for spell `id`.
function CK.damage_kind(id)
    id = tonumber(id)
    if not id then return nil end
    local k = kind_of[id]
    if k == nil then
        k = false
        local okE, enums = pcall(require, "common/enums")
        local F = okE and type(enums) == "table" and enums.spell_schools_flags or nil
        local okS, sch = pcall(function() return core.spell_book.get_spell_school(id) end)
        sch = okS and tonumber(sch) or nil
        if type(F) == "table" and type(F.contains) == "function" and sch and sch > 0 then
            local function has(name)
                local f = F[name]
                if type(f) ~= "number" then return false end
                local okc, v = pcall(F.contains, sch, f)
                return okc and v == true
            end
            local phys, holy, magic = has("Physical"), has("Holy"), false
            for i = 1, #MAGIC do if has(MAGIC[i]) then magic = true end end
            if phys and not holy and not magic then k = "PHYSICAL"
            elseif magic and not phys and not holy then k = "MAGICAL" end
        end
        kind_of[id] = k
    end
    return k or nil
end

--- True when `u` is immune to the damage kind of spell `id`; nil when it cannot be judged.
function CK.school_immune(u, id)
    local kind = CK.damage_kind(id)
    if not kind or not u then return nil end
    return cached(u, ":im" .. kind, function()
        local okE, enums = pcall(require, "common/enums")
        local D = okE and type(enums) == "table" and enums.damage_type_flags or nil
        if type(D) ~= "table" then
            local okd, d = pcall(function() return u.DMG end)
            D = okd and type(d) == "table" and d or nil
        end
        local flag = D and D[kind]
        if type(flag) ~= "number" then return nil end
        return bool(ask(u, "is_damage_immune", flag))
    end)
end
CK._kind_of = kind_of       -- tests
function CK.held(u)
    return cached(u, ":hld", function()
        local r, s = bool(ask(u, "is_rooted")), bool(ask(u, "is_stunned"))
        if r == true or s == true then return true end
        if r == nil and s == nil then return nil end
        return false
    end)
end

--- A pack member other than `target` under crowd control that breaks on
--- damage, within `radius` yd (+ 2 yd of hit box) of `center` (a unit):
--- that unit, else nil.
function CK.breaks_cc(center, radius, pack, target)
    if not center or type(pack) ~= "table" then return nil end
    local tg = guid(target)
    local r = (tonumber(radius) or 10) + 2
    for i = 1, #pack do
        local u = pack[i]
        local g = guid(u)
        if u and g ~= nil and g ~= tg and CK.weak_cc(u) == true then
            local d = tonumber(ask(center, "distance_to", u))
            if d and d <= r then return u end
        end
    end
    return nil
end

--- 1.2.168: a pack member under crowd control that breaks on damage within
--- `radius` yd (+ 2 yd of hit box) of the ground point `pos`: that unit, else nil. For a
--- ground spell, which lands at its own spot and not on the target.
function CK.breaks_cc_at(pos, radius, pack)
    if type(pos) ~= "table" or type(pack) ~= "table" then return nil end
    local okg, geometry = pcall(require, "geometry")
    if not okg or type(geometry) ~= "table" or type(geometry.distance_flat) ~= "function" then return nil end
    local r = (tonumber(radius) or 10) + 2
    for i = 1, #pack do
        local u = pack[i]
        if u and CK.weak_cc(u) == true then
            local at = ask(u, "get_position")
            local okd, d = pcall(geometry.distance_flat, pos, at)
            if at and okd and type(d) == "number" and d <= r then return u end
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- pull safety (1.2.170)
-- ---------------------------------------------------------------------------
local CRITTER = nil
local function critter_type()
    if CRITTER == nil then
        local ok, enums = pcall(require, "common/enums")
        CRITTER = (ok and type(enums) == "table" and type(enums.creature_type) == "table"
            and enums.creature_type.CRITTER) or false
    end
    return CRITTER
end

--- A unit of `units` that an area spell at `pos` (radius + 2 yd of hit box) would pull:
--- not in combat, not `target` (the one being opened on), not a critter. nil when none.
function CK.unpulled_near(pos, radius, units, target)
    if type(pos) ~= "table" or type(units) ~= "table" then return nil end
    local okg, geometry = pcall(require, "geometry")
    if not okg or type(geometry) ~= "table" or type(geometry.distance_flat) ~= "function" then return nil end
    local r = (tonumber(radius) or 10) + 2
    local tg = guid(target)
    for i = 1, #units do
        local u = units[i]
        local g = guid(u)
        if u and g ~= nil and g ~= tg and ask(u, "is_in_combat") == false then
            local at = ask(u, "get_position")
            local okd, d = pcall(geometry.distance_flat, pos, at)
            if at and okd and type(d) == "number" and d <= r then
                local kind = critter_type()
                if not kind or ask(u, "get_creature_type") ~= kind then return u end
            end
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- facing and approach
-- ---------------------------------------------------------------------------
--- Is `player` facing `u`? true / false, or nil (unknown).
-- 1.2.50: the client refused a cast / swing for facing within FACE_ERR_S seconds: judge by the stricter cone until it stops
CK.FACE_ANGLE_STRICT, CK.FACE_ERR_S = 40, 4
function CK.face_refused()
    local okE, EV = pcall(require, "events")
    if not okE or type(EV) ~= "table" or type(EV.face_error_since) ~= "function" then return false end
    local okT, now = pcall(function() return require("common/izi_sdk").now() end)
    return okT and EV.face_error_since(now - CK.FACE_ERR_S) == true
end

function CK.facing(player, u)
    if not player or not u then return nil end
    local angle = CK.face_refused() and CK.FACE_ANGLE_STRICT or CK.FACE_ANGLE
    local ok, v = pcall(function() return player:is_looking_at_unit(u, angle) end)
    if ok then return bool(v) end
    return nil
end

--- Is `u` walking towards `player`? true / false, or nil.
function CK.approaching(u, player)
    if not u or not player then return nil end
    return cached(u, ":apr", function() return bool(ask(u, "is_moving_towards_me", player)) end)
end

-- ===========================================================================
-- 0.1.77 / Party 0.2.57 COMBAT DECISIONS (plan 2026-12-11 "Polestar combat decisions on WoW Forever")
-- ===========================================================================
-- Declarations used (selected live stubs, API_dictionary/sources/sylvanas):
--   izi_sdk.lua 715  game_object:is_cc(min_remaining_ms, cc_flags, source_mask) -> active, mask, rem_ms, immune, weak
--   izi_sdk.lua 797  game_object:is_cc_immune(cc_flags, min_remaining_ms, ...)  -> immune, mask, rem_ms
--   izi_sdk.lua 845  game_object:is_damage_immune(type_flags, min_remaining_ms)  -> immune, ... (line 82 declares other
--                    numeric slots: only the FIRST result is read, with an explicit mask)
--   izi_sdk.lua 151/160  get_cast_start_ms / get_channel_start_ms; is_channeling_or_casting,
--                    get_active_cast_or_channel_id, get_channeling_or_casting_remaining_ms
--   game_object.lua 402  get_movement_flags() -> integer|nil (0x400 rooted; mapped on Forever)
--   game_object.lua 543  get_loss_of_control_info() -> { valid, spell_id, type, lockout_school, ... }
--   game_object.lua 443/455  get_active_spell_target(), is_active_spell_interruptable() (that spelling)
--   enums.lua 84 loss_of_control_type, 323 cc_flags (+ combine), 350 damage_type_flags
--   core.lua 245  COMBAT_LOG_EVENT_UNFILTERED args = flattened CombatLogGetCurrentEventInfo()
-- The native is_rooted and IZI is_rooted share one name on the same object with different signatures: neither is
-- called for the player here (is_cc with CC.ROOT and the movement flag instead).

local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "combat", fmt, ...) end
end

local enums_mod = nil
local function enums()
    if enums_mod == nil then
        local ok, e = pcall(require, "common/enums")
        enums_mod = (ok and type(e) == "table") and e or false
    end
    return enums_mod or nil
end

--- enums.cc_flags.combine over `names` (nil when a flag or combine is missing).
local mask_cache = {}
function CK.cc_mask(names)
    local key = table.concat(names, "|")
    local m = mask_cache[key]
    if m ~= nil then return m or nil end
    m = false
    local e = enums()
    local F = e and e.cc_flags or nil
    if type(F) == "table" then
        local vals = {}
        for i = 1, #names do
            local v = F[names[i]]
            if type(v) == "number" then vals[#vals + 1] = v end
        end
        if #vals == 1 then m = vals[1]
        elseif #vals > 1 and type(F.combine) == "function" then
            local ok, v = pcall(F.combine, unpack(vals))
            if ok and type(v) == "number" then m = v end
        end
    end
    mask_cache[key] = m
    return m or nil
end

-- ---- 1. immunity scoped to the proposed action ----------------------------
-- The crowd-control category of a control spell (izi cc_flags names). An unknown name is judged against CC.ANY.
CK.CC_OF = {
    ["Polymorph"] = { "INCAPACITATE" }, ["Gouge"] = { "INCAPACITATE" }, ["Repentance"] = { "INCAPACITATE" },
    ["Freezing Trap"] = { "INCAPACITATE" }, ["Sap"] = { "SAP" },
    ["Frost Nova"] = { "ROOT" }, ["Entangling Roots"] = { "ROOT" },
    ["Hammer of Justice"] = { "STUN" }, ["Kidney Shot"] = { "STUN", "KIDNEY_SHOT" }, ["Cheap Shot"] = { "STUN" },
    ["Concussion Blow"] = { "STUN" }, ["Bash"] = { "STUN" }, ["Pounce"] = { "STUN" }, ["War Stomp"] = { "STUN" },
    ["Fear"] = { "FEAR" }, ["Psychic Scream"] = { "FEAR" }, ["Intimidating Shout"] = { "FEAR" },
    ["Howl of Terror"] = { "FEAR" }, ["Scare Beast"] = { "FEAR" }, ["Turn Undead"] = { "FEAR" },
    ["Blind"] = { "DISORIENT" }, ["Banish"] = { "BANISH" }, ["Mind Control"] = { "MIND_CONTROL" },
}

--- Immune to BOTH damage kinds: no damage of any school lands (evading, a full bubble). nil when unreadable.
function CK.fully_immune(u)
    if not u then return nil end
    return cached(u, ":imAll", function()
        local e = enums()
        local D = e and e.damage_type_flags or nil
        if type(D) ~= "table" or type(D.PHYSICAL) ~= "number" or type(D.MAGICAL) ~= "number" then return nil end
        local p, m = bool(ask(u, "is_damage_immune", D.PHYSICAL)), bool(ask(u, "is_damage_immune", D.MAGICAL))
        if p == true and m == true then return true end
        if p == nil and m == nil then return nil end
        return false
    end)
end

--- Why `u` cannot be affected by the proposed action, or nil. kind: "damage" | "cc" | "snare" | "interrupt".
--- damage     combat-log untouchable; the spell's own recorded IMMUNE (CK.spell_blocked); its damage kind
---            (PHYSICAL / MAGICAL mask); unknown / Holy / mixed school or the wand: only both kinds immune
--- cc         is_cc_immune(mask of the spell's category); untouchable
--- snare      is_slow_immune(); untouchable
--- interrupt  never on immunity: the enemy cast and the interrupt's own gates decide
function CK.immune_for(u, kind, id, name)
    if not u or kind == "interrupt" then return nil end
    if CK.untouchable(u) == true then return "target immune (combat log)" end
    if kind == "cc" then
        local cat = name and CK.CC_OF[name] or nil
        local mask = cat and CK.cc_mask(cat) or nil
        if CK.cc_immune(u, mask) == true then return "target immune to crowd control" end
        return nil
    end
    if kind == "snare" then
        if CK.slow_immune(u) == true then return "target immune to slows" end
        return nil
    end
    if name and CK.spell_blocked(u, name) then return "target immune to " .. tostring(name) .. " (combat log)" end
    local dk = (name ~= "Shoot") and CK.damage_kind(id) or nil
    if dk then
        if CK.school_immune(u, id) == true then return "target immune to " .. string.lower(dk) .. " damage" end
        return nil
    end
    if CK.fully_immune(u) == true then return "target immune" end
    return nil
end

--- Units of `units` an area spell would hit uselessly (untouchable, or immune to spell `id` / `name`) within
--- `radius` (+2 yd hit box) of `center` (a unit). Counted only for the AoE threshold.
function CK.immune_in(center, radius, units, id, name)
    if not center or type(units) ~= "table" then return 0 end
    local r, n = (tonumber(radius) or 10) + 2, 0
    for i = 1, #units do
        local u = units[i]
        if u and (CK.untouchable(u) == true or CK.immune_for(u, "damage", id, name) ~= nil) then
            local d = tonumber(ask(center, "distance_to", u))
            if d and d <= r then n = n + 1 end
        end
    end
    return n
end

-- ---- one spell that keeps reporting IMMUNE (combat log) --------------------
-- SPELL_MISSED from the player with missType "IMMUNE" (flattened payload: [2] sub event, [4] source guid,
-- [8] dest guid, [12] spell id, [13] spell name, [15] miss type) suppresses ONLY that spell against that GUID for
-- IMMUNE_S; a hit of the same spell (SPELL_DAMAGE / SPELL_PERIODIC_DAMAGE / SPELL_AURA_APPLIED) clears it. Resist,
-- absorb, evade and no health change are not immunity. The callback only compares strings and stores a time; the
-- player's GUID is read on the update tick (CK.control). The payload positions are the standard ones and are checked
-- (types and values) before use - a different layout records nothing.
CK.IMMUNE_S = 15
local blocked = {}           -- dest guid .. "|" .. lower(name) -> until (CK clock)
local blocked_n = 0
local my_guid = nil
CK.interrupts = {}           -- 1.: the player's own SPELL_INTERRUPTs: { at, dest, id } (newest last, max 8)

local function bkey(g, name) return tostring(g) .. "|" .. string.lower(tostring(name)) end

CK.now = now
function CK.note_player_guid(g) if type(g) == "string" and g ~= "" then my_guid = g end end

function CK.on_combat_log(args)
    if type(args) ~= "table" or not my_guid then return end
    local sub = args[2]
    if args[4] ~= my_guid then return end
    local dest, name = args[8], args[13]
    if type(dest) ~= "string" or dest == "" then return end
    if sub == "SPELL_MISSED" then
        if args[15] == "IMMUNE" and type(name) == "string" and name ~= "" then
            local k = bkey(dest, name)
            if not blocked[k] then
                blocked_n = blocked_n + 1
                if blocked_n > 128 then blocked, blocked_n = {}, 1 end
            end
            blocked[k] = now() + CK.IMMUNE_S
        end
    elseif sub == "SPELL_DAMAGE" or sub == "SPELL_PERIODIC_DAMAGE" or sub == "SPELL_AURA_APPLIED" then
        if type(name) == "string" then blocked[bkey(dest, name)] = nil end
    elseif sub == "SPELL_INTERRUPT" then
        local list = CK.interrupts
        list[#list + 1] = { at = now(), dest = dest, id = tonumber(args[15]) }
        if #list > 8 then table.remove(list, 1) end
    end
end

--- Spell `name` was seen IMMUNE on `u` within IMMUNE_S (expiry permits a retry).
function CK.spell_blocked(u, name)
    if not u or not name then return false end
    local k = bkey(guid(u) or "?", name)
    local t = blocked[k]
    if not t then return false end
    if now() >= t then blocked[k] = nil return false end
    return true
end

--- True when the player interrupted `dest_guid` (combat-log evidence) since `since` (CK clock).
function CK.interrupted_by_me(dest_guid, since)
    for i = #CK.interrupts, 1, -1 do
        local r = CK.interrupts[i]
        if r.at >= (since or 0) and (dest_guid == nil or r.dest == tostring(dest_guid)) then return true end
    end
    return false
end

-- ---- 2. the player's control state ----------------------------------------
-- Read once per combat update (cached CACHE_S). Sources: the movement flag 0x400 (native), the loss-of-control info
-- when valid (native; type mapped with enums.loss_of_control_type; lockout_school for a school lock), and IZI is_cc(0,
-- mask) - min_remaining 0 includes effects about to expire. Concurrent effects are kept apart: a root ending while
-- still stunned keeps the player immobile. An unreadable source stays unknown; a confirmed root/stun is kept
-- CTRL_HOLD_S when every read drops out, never established by a nil read or a player standing still.
CK.ROOT_BIT = 0x400
CK.CTRL_HOLD_S = 1.0
local UNABLE = { "STUN", "FEAR", "INCAPACITATE", "DISORIENT", "SAP", "HORROR", "CYCLONE", "MIND_CONTROL", "BANISH",
    "MORTAL_COIL", "RANDOM_STUN", "KIDNEY_SHOT", "BLINDING_LIGHT", "SCATTER" }
local ctl = { t = -1e9, v = nil, root_at = nil, unable_at = nil, was = false, epoch = 0, cleared_at = -1e9 }
local LOC = nil              -- loss_of_control_type value -> "root" | "unable" | "silence" | "school"

local function loc_map()
    if LOC ~= nil then return LOC or nil end
    LOC = false
    local e = enums()
    local T = e and e.loss_of_control_type or nil
    if type(T) == "table" then
        LOC = {}
        local function put(k, v) if type(T[k]) == "number" then LOC[T[k]] = v end end
        put("ROOT", "root")
        for _, k in ipairs({ "STUN", "STUN_MECHANIC", "FEAR", "FEAR_MECHANIC", "CONFUSE", "CHARM", "POSSES" }) do put(k, "unable") end
        put("SILENCE", "silence") put("PACIFY_SILENCE", "silence")
        put("SCHOOL_INTERRUPT", "school")
    end
    return LOC or nil
end

local function has_bit(flags, b)
    return type(flags) == "number" and math.floor(flags / b) % 2 == 1
end

--- The player's control state: { known, rooted, unable, silenced, school_lock, slowed, immobile } (each true / false /
--- nil = unknown; school_lock = a schools_flag or nil). immobile = rooted or unable, confirmed only.
function CK.control(player)
    local t = now()
    if ctl.v and (t - ctl.t) < CACHE_S then return ctl.v end
    local v = { known = false }
    if not player or ask(player, "is_valid") == false then ctl.t, ctl.v = t, v return v end
    CK.note_player_guid(guid(player))
    local e = enums()
    local F = e and e.cc_flags or nil
    -- native movement flag
    local flags = ask(player, "get_movement_flags")
    local r_native = type(flags) == "number" and has_bit(flags, CK.ROOT_BIT) or nil
    -- native loss of control
    local info = ask(player, "get_loss_of_control_info")
    local lt = nil
    if (type(info) == "table" or type(info) == "userdata") then
        local okv, valid = pcall(function() return info.valid end)
        if okv and valid == true then
            local m = loc_map()
            local okt, ty = pcall(function() return info.type end)
            lt = m and okt and m[ty] or nil
            if lt == "school" then
                local oks, sch = pcall(function() return info.lockout_school end)
                v.school_lock = oks and tonumber(sch) or nil
                if v.school_lock and v.school_lock <= 0 then v.school_lock = nil end
            end
        end
    end
    -- IZI: the first result of is_cc(0, mask)
    local r_izi, u_izi, s_izi = nil, nil, nil
    if type(F) == "table" then
        if type(F.ROOT) == "number" then r_izi = bool(ask(player, "is_cc", 0, F.ROOT)) end
        local um = CK.cc_mask(UNABLE)
        if um then u_izi = bool(ask(player, "is_cc", 0, um)) end
        if type(F.SILENCE) == "number" then s_izi = bool(ask(player, "is_cc", 0, F.SILENCE)) end
    end
    local function merge(a, b, c)
        if a == true or b == true or c == true then return true end
        if a == nil and b == nil and c == nil then return nil end
        return false
    end
    v.rooted = merge(r_native, r_izi, lt == "root" or nil)
    v.unable = merge(u_izi, lt == "unable" or nil, nil)
    v.silenced = merge(s_izi, lt == "silence" or nil, nil)
    v.slowed = bool(ask(player, "is_slowed", CK.SLOW_PCT, 0))
    -- a confirmed effect is kept CTRL_HOLD_S while its reads drop out
    if v.rooted == true then ctl.root_at = t elseif v.rooted == nil and ctl.root_at and t - ctl.root_at < CK.CTRL_HOLD_S then v.rooted = true end
    if v.unable == true then ctl.unable_at = t elseif v.unable == nil and ctl.unable_at and t - ctl.unable_at < CK.CTRL_HOLD_S then v.unable = true end
    v.known = v.rooted ~= nil or v.unable ~= nil
    v.immobile = v.rooted == true or v.unable == true
    if v.immobile and not ctl.was then
        trail("control: %s - holding new movement", v.unable == true and "unable to act" or "rooted")
    elseif not v.immobile and ctl.was then
        ctl.epoch, ctl.cleared_at = ctl.epoch + 1, t
        trail("control cleared - movement may resume")
    end
    ctl.was = v.immobile
    ctl.t, ctl.v = t, v
    return v
end

--- Confirmed immobilized (rooted, stunned, feared ...): new walks, chases, flees and follows are held.
function CK.immobilized(player)
    local p = player
    if p == nil then
        local ok, me = pcall(function() return core.object_manager.get_local_player() end)
        p = ok and me or nil
    end
    return CK.control(p).immobile == true
end
--- Increments each time control clears (movement baselines restart from it).
function CK.control_epoch() return ctl.epoch end

local SCHOOLS = { "Physical", "Holy", "Fire", "Nature", "Frost", "Shadow", "Arcane" }
--- Spell `id` belongs to the locked school `lock`: true / false; nil when either school cannot be read (left to
--- normal castability).
function CK.school_locked(lock, id)
    if type(lock) ~= "number" or lock <= 0 then return false end
    local e = enums()
    local F = e and e.spell_schools_flags or nil
    if type(F) ~= "table" or type(F.contains) ~= "function" then return nil end
    local okS, sch = pcall(function() return core.spell_book.get_spell_school(id) end)
    sch = okS and tonumber(sch) or nil
    if not sch or sch <= 0 then return nil end
    for i = 1, #SCHOOLS do
        local f = F[SCHOOLS[i]]
        if type(f) == "number" then
            local ok1, a = pcall(F.contains, lock, f)
            local ok2, b = pcall(F.contains, sch, f)
            if ok1 and ok2 and a == true and b == true then return true end
        end
    end
    return false
end

--- Why the player cannot cast spell `id` now under its control state, or nil. opts.under_cc = the spell is usable
--- while unable to act (a break). Physical school abilities are not silenced.
function CK.cast_blocked(player, id, opts)
    local v = CK.control(player)
    if v.unable == true and not (type(opts) == "table" and opts.under_cc == true) then return "unable to act" end
    if v.school_lock then
        local locked = CK.school_locked(v.school_lock, id)
        if locked == true then return "school locked" end
    end
    if v.silenced == true and CK.damage_kind(id) ~= "PHYSICAL" then
        local e = enums()
        local F = e and e.spell_schools_flags or nil
        local okS, sch = pcall(function() return core.spell_book.get_spell_school(id) end)
        sch = okS and tonumber(sch) or nil
        if sch and type(F) == "table" and type(F.Physical) == "number" and sch == F.Physical then return nil end
        if sch then return "silenced" end
    end
    return nil
end

-- ---- 3. the identity of an enemy cast ---------------------------------------
--- The cast or channel `u` is doing now: { guid, id, kind = "cast" | "channel", start, rem, interruptible, key } or
--- nil. key = guid:id:kind:start; nil key when the identity cannot be read (insufficient to cancel the player's cast).
function CK.cast_of(u)
    if not u or ask(u, "is_valid") ~= true then return nil end
    if ask(u, "is_channeling_or_casting") ~= true then return nil end
    local id = tonumber(ask(u, "get_active_cast_or_channel_id")) or 0
    if id <= 0 then return nil end
    local rem = tonumber(ask(u, "get_channeling_or_casting_remaining_ms")) or 0
    local channel = ask(u, "is_channelling_spell") == true
    local kind = channel and "channel" or "cast"
    local start = tonumber(ask(u, channel and "get_channel_start_ms" or "get_cast_start_ms")) or 0
    local g = guid(u)
    local c = { unit = u, guid = g, id = id, kind = kind, start = start, rem = rem,
        interruptible = ask(u, "is_active_spell_interruptable") == true }
    if g and start > 0 then c.key = g .. ":" .. id .. ":" .. kind .. ":" .. string.format("%.0f", start) end
    return c
end

--- `c` (CK.cast_of) is still the same live, interruptible cast with time left.
function CK.same_cast(c)
    if type(c) ~= "table" or not c.unit then return false end
    local n = CK.cast_of(c.unit)
    if not n or not n.interruptible or n.rem <= 0 then return false end
    if c.key == nil or n.key == nil then return false end
    return n.key == c.key
end

--- The unit the cast is aimed at (native get_active_spell_target), or nil when unknown.
function CK.cast_recipient(u)
    local t = ask(u, "get_active_spell_target")
    if t ~= nil and ask(t, "is_valid") == true and guid(t) ~= nil then return t end
    return nil
end

function CK._reset_decisions()
    blocked, blocked_n, my_guid = {}, 0, nil
    CK.interrupts = {}
    ctl = { t = -1e9, v = nil, root_at = nil, unable_at = nil, was = false, epoch = 0, cleared_at = -1e9 }
end

function CK._reset() cache, cache_n = {}, 0 CK._reset_decisions() end

return CK
