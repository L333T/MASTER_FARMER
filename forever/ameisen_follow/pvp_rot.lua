-- ============================================================================
-- Auto BG - pvp_rot.lua
-- PvP rotations by class and spec, and the cast helpers they share.
-- ============================================================================
-- ROTATIONS[class_id][spec] is a module with tick(ctx) -> true when it cast.
-- Dedicated: 7.1 Elemental Shaman (rot_shaman_elemental.lua), 7.2 Enhancement
-- Shaman (rot_shaman_enhancement.lua), every Mage spec (rot_mage_arcane.lua,
-- the Arcane/Frost 40/21 priority). Every other class / spec runs GENERIC
-- below: the spellbook roles from spells.lua
-- (interrupt on a cast, execute under 25 %, cooldowns, DoTs not on the target,
-- finishers, strikes, fillers), a direct self heal under 35 %, self buffs.
--
-- Every spell goes through the Spells tab: a spell whose box is off is never
-- cast. Casts are Core API: spellcheck.can_cast (spell_helper: known, cooldown,
-- cost, range, line of sight, facing) then core.input.cast_target_spell.
-- One cast per tick, none while casting / channelling.
--
-- ctx = { me, target, enemies = { {unit, dist, class_id, guid}, ... } nearest
-- first, allies = same shape, now, moving (only instants), in_combat }
-- ============================================================================

local follow = require("follow")
local spells = require("spells")
local spellcheck = require("spellcheck")
local ilog = require("ialog")

local H = {}
-- 3.27.0: English names of client-named spells and auras (Korean client support, locale.lua)
H.LOC = require("locale")
local m = follow.m

H.last = ""
H.last_t = -1e9

-- -------------------------------------------------------------- spells ---
--- Best-rank id of a learned spell whose Spells-tab box is on, or nil.
function H.id(name)
    local id, fam = spells.find_name(name)
    if not id or not fam or not spells.enabled(fam) then return nil end
    return id
end

function H.known(name) return H.id(name) ~= nil end

--- 3.15.0: the id of learned rank `n` (1 = the lowest learned) of `name` when its
--- Spells-tab box is on, else nil. Ranks come from the spell book scan (fam.ranks, sorted).
function H.rank_id(name, n)
    local _, fam = spells.find_name(name)
    if not fam or not spells.enabled(fam) or type(fam.ranks) ~= "table" then return nil end
    return fam.ranks[n]
end

-- 2.1.0 COOLDOWNS (21:24 log: Chain Lightning "cast" every 1.5 s - its 6 s
-- cooldown was not seen by spell_helper on this client): three answers, any
-- "on cooldown" wins - spell_helper, the game's own get_spell_cooldown, and
-- our record of when we cast it plus its base cooldown (get_spell_base_cooldown).
local used = {}               -- id -> time we cast it
local base_cd = {}            -- id -> seconds

local function now_s()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

local function base_cooldown(id)
    if base_cd[id] == nil then
        local ok, info = pcall(core.spell_book.get_spell_base_cooldown, id)
        local ms = (ok and type(info) == "table" and tonumber(info.cooldown_ms)) or 0
        base_cd[id] = ms / 1000
    end
    return base_cd[id]
end

--- 2.65.0: drop our own record of a cast. The record is written when the cast
--- is SENT, so a cast we cancel ourselves (fake-cast, the Earth Shock cancel)
--- or a cooldown the game resets (Cold Snap) kept the spell locked for its
--- whole base cooldown. Takes a spell id or a name.
function H.forget_cooldown(spell)
    local id = spell
    if type(spell) == "string" then id = H.id(spell) end
    if id ~= nil then used[id] = nil end
end

--- 2.65.0: cancel our own cast and forget its record (it never went out).
function H.cancel_own_cast(me)
    local id = m(me, "get_active_spell_id")
    if type(id) ~= "number" or id <= 0 then id = m(me, "get_active_channel_spell_id") end
    if not require("actions").send("cancel", id or "cast", core.input.cancel_spells) then return false end
    if type(id) == "number" and id > 0 then used[id] = nil end
    return true
end

--- Off cooldown?
function H.cooldown_ready(id)
    if spellcheck.on_cooldown(id) == true then return false end
    local ok, cd = pcall(core.spell_book.get_spell_cooldown, id)
    if ok and type(cd) == "number" and cd > 0 then return false end
    local u = used[id]
    if u then
        local b = base_cooldown(id)
        if b > 1.5 and (now_s() - u) < b then return false end
    end
    return true
end

-- 2.1.0 LINE OF SIGHT (user: "Do not attempt to cast unless enemy target is in
-- player LoS"). The 2.0.3 crash rule stays: no ray at a model that is not
-- loaded (the M2HitTest crash class - Questing & Grinding 2.309.0 gated its
-- ray the same way). So a target is in sight only when
--   * the game has not just refused a cast at it with "not in line of sight"
--     (UI_ERROR_MESSAGE -> H.on_error: blocked LOS_BLOCK s), and
--   * its model is loaded (get_attachment_name_position is not the zero
--     vector), and
--   2.2.1: no line-of-sight ray in combat (the game crashed at 22:24:45 and
--   22:26:27 - those walks were simple_movement, later found to be the crash
--   cause, combatmove.lua). 2.11.3 brings back a world-only ray (below).
local LOS_BLOCK, LOS_TTL = 1.5, 0.2      -- 2.5.0: was 2.5 / 0.4 (re-try a target sooner)
local los_block = {}          -- guid -> until
local los_cache = {}          -- guid -> { t, ok }
H.last_target_guid = nil

function H.on_error(text)
    if type(text) ~= "string" then return end
    local s = text:lower()
    if H.LOC.has_word(s, "err_los") and H.last_target_guid ~= nil then     -- 3.27.0: English and Korean text
        los_block[tostring(H.last_target_guid)] = now_s() + LOS_BLOCK
    end
end

-- 2.11.3 ENSURE LOS (user: "ENSURE LOS for spell casting"): on top of the two
-- signals above, a world ray before every cast at another unit -
-- core.graphics.trace_line(player eye, target eye, WmoCollision | Terrain) (graphics.md: true
-- = a clear line). Buildings, tunnels, walls and hills block; the flags that test
-- MODELS (EntityCollision / EntityRender / doodads - the M2HitTest crash class,
-- and the LineOfSight preset 0x100010 carries EntityCollision) are never set.
-- Only after the model-loaded check, at most once per target per LOS_TTL, and
-- a blocked answer blocks the target LOS_BLOCK s like the game's own refusal
-- (pvp.lua then walks closer). A missing enums table / trace_line / vec3 leaves
-- the two older signals in charge.
H.LOS_TRACE = true
H.EYE_Z = 1.6                 -- yd above the feet: both ends of the ray
local los_flags = nil
local function trace_flags()
    if los_flags then return los_flags end
    local ok, enums = pcall(require, "common/enums")
    local cf = ok and type(enums) == "table" and enums.collision_flags or nil
    if type(cf) == "table" and type(cf.combine) == "function" then        -- 2.14.0: the enum's own combine
        local okc, v = pcall(cf.combine, "WmoCollision", "Terrain")
        if okc and type(v) == "number" then los_flags = v end
    end
    if not los_flags and type(cf) == "table" and type(cf.WmoCollision) == "number" and type(cf.Terrain) == "number" then
        los_flags = cf.WmoCollision + cf.Terrain              -- 0x10 + 0x100, distinct bits
    end
    return los_flags
end
local vec3_lib = nil
local function eye(p)
    if vec3_lib == nil then
        local ok, v = pcall(require, "common/geometry/vector_3")
        vec3_lib = (ok and type(v) == "table" and type(v.new) == "function") and v or false
    end
    if not vec3_lib or type(p) ~= "table" or type(p.x) ~= "number" then return nil end
    local ok, v = pcall(vec3_lib.new, p.x, p.y, (p.z or 0) + H.EYE_Z)
    return ok and v or nil
end
H.stats_los = { rays = 0, blocked = 0 }

--- false = the world ray says a wall / building / hill is between us; true = clear
--- or no answer (the older signals decide).
-- 2.66.0: the second return value says whether the ray REALLY RAN. Every "return
-- true" below is an assumption, not an answer: the rays are off for the session
-- (the shared client-health flag), the client has no trace_line, or a position
-- could not be read. An assumed line of sight must not be what hands movement
-- from Sentinel to the combat mover (pvp.lua handoff_ok), so the caller is told.
local function ray_clear(me, target)
    if not H.LOS_TRACE then return true, false end
    local flags = trace_flags()
    local graphics = core and core.graphics
    if not flags or type(graphics) ~= "table" or type(graphics.trace_line) ~= "function" then return true, false end
    local a, b = eye(m(me, "get_position")), eye(m(target, "get_position"))
    if not a or not b then return true, false end
    local ok, clear = pcall(graphics.trace_line, a, b, flags)
    H.stats_los.rays = H.stats_los.rays + 1
    if ok and clear == false then
        H.stats_los.blocked = H.stats_los.blocked + 1
        return false, true
    end
    return true, ok == true and type(clear) == "boolean"
end

-- 3.24.1 FLOOR RAY (log 2026-12-13 21:19: an ally beside us and two enemies in the WSG flag-room tunnel were
-- called "under the ground" - coords_helper:get_terrain_height reads the terrain, not building floors): a short
-- ray straight down from FLOOR_UP yd above `p` to FLOOR_DOWN yd below it, the same flags and reading as the
-- line-of-sight ray (WmoCollision | Terrain; false = something hit). true = a floor under it, false = nothing
-- under it, nil = no answer (the rays are off, no trace_line, no vec3).
H.FLOOR_UP, H.FLOOR_DOWN = 1.5, 4
function H.floor_below(p)
    if not H.LOS_TRACE or type(p) ~= "table" or type(p.x) ~= "number" or type(p.z) ~= "number" then return nil end
    local flags = trace_flags()
    local graphics = core and core.graphics
    if not flags or type(graphics) ~= "table" or type(graphics.trace_line) ~= "function" then return nil end
    eye(p)                                                          -- loads vec3_lib
    if not vec3_lib then return nil end
    local ok1, a = pcall(vec3_lib.new, p.x, p.y, p.z + H.FLOOR_UP)
    local ok2, b = pcall(vec3_lib.new, p.x, p.y, p.z - H.FLOOR_DOWN)
    if not (ok1 and ok2 and a and b) then return nil end
    local ok, clear = pcall(graphics.trace_line, a, b, flags)
    H.stats_los.rays = H.stats_los.rays + 1
    if not ok or type(clear) ~= "boolean" then return nil end
    return clear == false
end

-- 2.23.0 LINE OF SIGHT BY THE GAME (restedXP_questing 4.14.0 improvement 12,
-- the user's OK 2026-10-24 for game rays): after the model-loaded check (the
-- crash rule stays), the game's own answer - izi me:los_to(target), else
-- core.graphics.is_line_of_sight(me, target) - decides first: false = out of
-- sight (blocked like a refusal), true = in sight (no world ray needed). Each
-- unit is asked at most every GAME_TTL s, only within GAME_MAX yd; GAME_ERRORS
-- call errors switch it off for the session (logged) and the world ray decides
-- again. H.GAME_LOS = false turns it off.
H.GAME_LOS = true
local GAME_TTL, GAME_MAX, GAME_ERRORS, GAME_CACHE_MAX = 0.3, 60, 3, 64
local game = { errors = 0, off = false, cache = {}, n = 0, said = false }
H._game = game

--- The game's line of sight from `me` to `target`: true / false, or nil
--- (off, too far, no call, or the call failed).
local function game_los(me, target, key)
    if not H.GAME_LOS or game.off then return nil end
    local a, b = m(me, "get_position"), m(target, "get_position")
    if type(a) ~= "table" or type(b) ~= "table" or type(a.x) ~= "number" or type(b.x) ~= "number" then return nil end
    if (a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + ((a.z or 0) - (b.z or 0)) ^ 2 > GAME_MAX * GAME_MAX then return nil end
    local t = now_s()
    local e = key ~= nil and game.cache[key] or nil
    if e and (t - e.t) < GAME_TTL then return e.v end
    local v, failed = nil, false
    local okf, lt = pcall(function() return me.los_to end)
    if okf and type(lt) == "function" then
        local ok, r = pcall(lt, me, target)
        if ok and type(r) == "boolean" then v = r elseif not ok then failed = true end
    end
    if v == nil then
        local gr = core and core.graphics
        if type(gr) == "table" and type(gr.is_line_of_sight) == "function" then
            local ok, r = pcall(gr.is_line_of_sight, me, target)
            if ok and type(r) == "boolean" then v, failed = r, false elseif not ok then failed = true end
        end
    end
    if failed and v == nil then
        game.errors = game.errors + 1
        if game.errors >= GAME_ERRORS then
            game.off = true
            if not game.said then
                game.said = true
                ilog.info("game line-of-sight check failed %d times - world ray only for this session", game.errors)
            end
        end
        return nil
    end
    if key ~= nil and v ~= nil then
        if not game.cache[key] then
            game.n = game.n + 1
            if game.n > GAME_CACHE_MAX then game.cache, game.n = {}, 1 end
        end
        game.cache[key] = { t = t, v = v }
    end
    return v
end
H.game_los = game_los

--- Is `target` in the player's line of sight (safe check, see above)?
function H.in_sight(me, target, id)
    local g = m(target, "get_guid")
    local key = g ~= nil and tostring(g) or nil
    local t = now_s()
    if key and (los_block[key] or 0) > t then return false end
    local c = key and los_cache[key]
    if c and t - c.t < LOS_TTL then return c.ok end
    local p = m(target, "get_attachment_name_position")
    local loaded = type(p) == "table" and type(p.x) == "number" and not (p.x == 0 and p.y == 0 and p.z == 0)
    -- 2.23.0: the game's answer first (only at a loaded model), else the world ray
    local seen = nil
    if loaded then seen = game_los(me, target, key) end
    -- 2.11.3: no ray at a model not loaded. 2.66.0: `sure` records whether this
    -- answer came from a real check (the game's own line of sight, or a ray that
    -- ran) or is only an assumption - same answer as before, one more fact kept.
    local ok, sure
    if not loaded then ok, sure = false, true                 -- no model: that IS the answer
    elseif seen == false then ok, sure = false, true
    elseif seen == true then ok, sure = true, true
    else ok, sure = ray_clear(me, target) end
    if loaded and not ok and key then
        los_block[key] = t + LOS_BLOCK
        ilog.write("los_ray", 3, "no line of sight to %s (wall / terrain) - not cast, walking closer",
            tostring(m(target, "get_name") or "?"))
    end
    if key then los_cache[key] = { t = t, ok = ok, sure = sure } end
    return ok
end

--- 2.66.0: did the last H.in_sight answer for `target` come from a REAL check?
--- False when neither the game's line of sight nor a world ray could answer and
--- the "in sight" is an assumption (the rays switched off for the session, a
--- client with no trace_line). Unknown counts as sure: a target never asked
--- about is not an unverified one, and nothing may freeze on this.
function H.sight_sure(target)
    local g = m(target, "get_guid")
    local key = g ~= nil and tostring(g) or nil
    local c = key and los_cache[key]
    return not (c and c.sure == false)
end

-- 2.2.5: Lightning Bolt / Chain Lightning reach 36 yd (Storm Reach +20% of 30) -
-- the client's spell range is the base 30. The game still refuses a cast that is
-- really out of range. 2.11.3: HARDCODED (was the Attack within (yd) slider).
H.opts = H.opts or {}
H.LONG_REACH = { ["Lightning Bolt"] = true, ["Chain Lightning"] = true }
H.LONG_REACH_YD = 36

--- Max range of a spell id in yards (core.spell_book.get_spell_max_range), or nil.
function H.max_range(id)
    local ok, r = pcall(core.spell_book.get_spell_max_range, id)
    r = (ok and type(r) == "number" and r > 0) and r or nil
    local okn, name = pcall(H.LOC.spell_name, id)
    if okn and H.LONG_REACH[name] and (not r or H.LONG_REACH_YD > r) then r = H.LONG_REACH_YD end
    return r
end

-- 2.2.0 IMMUNITY (user: "Do not attempt to cast on a target that has a buff to
-- make our spells immune"): an enemy under one of these is never cast at and
-- is passed over when a target is chosen (pvp.lua). Blessing of Protection is
-- not here - it stops physical attacks only, spells still land.
H.IMMUNE = {
    ["Divine Shield"] = true, ["Ice Block"] = true, ["Divine Protection"] = true,
    ["Cloak of Shadows"] = true, ["Spell Reflection"] = true, ["Cyclone"] = true,
    ["Banish"] = true, ["Diplomatic Immunity"] = true,
}

--- Is `u` (an enemy) immune to our spells right now?
function H.immune(u)
    return H.any_aura(u, H.IMMUNE, false) ~= nil or H.any_aura(u, H.IMMUNE, true) ~= nil
end

-- 2.20.0 (user: "Always attack the best enemy target, swapping targets if needed to continue
-- DPS"): an enemy is ATTACKABLE when it is alive, not immune (the aura list above or
-- pvp_helper:is_damage_immune) and not held in a crowd control that damage would break -
-- pvp_helper:is_crowd_controlled(INCAPACITATE | DISORIENT | SAP | CYCLONE), else these
-- debuff names. A target that stops being attackable is swapped for the next best one.
H.BREAKABLE_CC = {
    ["Polymorph"] = true, ["Sap"] = true, ["Blind"] = true, ["Gouge"] = true, ["Repentance"] = true,
    ["Hibernate"] = true, ["Freezing Trap Effect"] = true, ["Wyvern Sting"] = true, ["Scatter Shot"] = true,
    ["Seduction"] = true, ["Cyclone"] = true, ["Sleep"] = true,
}
local HEALS_BY_CLASS_REF = {}       -- 2.20.0: filled once HEALS_BY_CLASS is defined below
local sense_mod = nil
local function sense_lib()
    if sense_mod == nil then
        local ok, s = pcall(require, "sense")
        sense_mod = (ok and type(s) == "table") and s or false
    end
    return sense_mod or nil
end

--- Can `u` be attacked now? false, why when not.
function H.attackable(me, u)
    if u == nil or m(u, "is_valid") ~= true or m(u, "is_dead") == true or m(u, "is_ghost") == true then return false, "dead" end
    if H.immune(u) then return false, "immune" end
    local sn = sense_lib()
    if sn and type(sn.immune) == "function" and sn.immune(u) then return false, "immune" end
    local cc = nil
    if sn and type(sn.breakable_cc) == "function" then cc = sn.breakable_cc(u) end    -- (false stays false)
    if cc == nil then cc = H.any_aura(u, H.BREAKABLE_CC, true) ~= nil end
    if cc then return false, "crowd controlled (damage would break it)" end
    return true
end

--- 2.20.0 (user: "If enemy target is unable to be attacked and raid members are within
--- casting distance and need healing then begin healing until a enemy target exists that
--- can be attacked"): the most hurt of us / an ally within 40 yd under HEAL_BELOW %, in
--- combat too. unit (nil = self), health % - or nil.
function H.heal_pick(ctx)
    local me = ctx.me
    if not HEALS_BY_CLASS_REF[m(me, "get_class")] then return nil end
    local best, best_hp, self = nil, H.HEAL_BELOW, false
    if H.hp(me) < best_hp then best, best_hp, self = me, H.hp(me), true end
    for _, a in ipairs(ctx.allies or {}) do
        if a.dist <= 40 and m(a.unit, "is_dead") ~= true and m(a.unit, "is_ghost") ~= true then
            local hp = H.hp(a.unit)
            if hp < best_hp then best, best_hp, self = a.unit, hp, false end
        end
    end
    if not best then return nil end
    return best, best_hp, self
end

-- 2.45.0 SHAMAN HEAL RULES (user 2026-10-27: "Heal raid member targets when raid
-- member's health is below 30% use Healing Wave. if 2 or more raid members health is
-- below 60% and within 15 yards of each other use Chain Heal. if raid members health is
-- below 60% use Lesser Healing Wave."). Before this a Shaman just cast the FIRST
-- castable spell of { Lesser Healing Wave, Healing Wave, Chain Heal } - no thresholds,
-- and Chain Heal never chosen for a group. The order below matters: someone about to
-- die outranks a tidy cluster, and the cluster outranks one hurt member.
H.SHAMAN_CRIT_HP = 30         -- under this: Healing Wave (the big one)
H.SHAMAN_LOW_HP = 60          -- under this: Chain Heal (clustered) or Lesser Healing Wave
H.CHAIN_YD = 15               -- members this close to each other count as one cluster
H.CHAIN_MIN = 2               -- members in the cluster before Chain Heal is worth it
local SHAMAN_CLASS = 7

local function heal_gap(a, b)
    if type(a) ~= "table" or type(b) ~= "table" then return nil end
    local dx, dy, dz = (a.x or 0) - (b.x or 0), (a.y or 0) - (b.y or 0), (a.z or 0) - (b.z or 0)
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

--- Us and every living ally within reach, with health and position.
local function heal_pool(ctx)
    local me = ctx.me
    local pool = { { unit = me, hp = H.hp(me), self = true, pos = m(me, "get_position") } }
    for _, a in ipairs(ctx.allies or {}) do
        if a.dist <= 40 and m(a.unit, "is_dead") ~= true and m(a.unit, "is_ghost") ~= true then
            pool[#pool + 1] = { unit = a.unit, hp = H.hp(a.unit), self = false, pos = m(a.unit, "get_position") }
        end
    end
    return pool
end

local function heal_name(p)
    if p.self then return "us" end
    return tostring(m(p.unit, "get_name") or "?")
end

--- 2.45.0: the Shaman's three rules. True when a heal went out.
function H.shaman_heal(ctx)
    local me = ctx.me
    if m(me, "get_class") ~= SHAMAN_CLASS then return false end
    local pool = heal_pool(ctx)

    -- 1. anyone under 30 %: Healing Wave on them
    local crit, crit_hp = nil, H.SHAMAN_CRIT_HP
    for _, p in ipairs(pool) do
        if p.hp < crit_hp then crit, crit_hp = p, p.hp end
    end
    -- the unit is passed even for ourselves: `self and nil or unit` is the Lua trap
    -- that always yields `unit`, so this says plainly what the heal is aimed at
    if crit and H.cast("Healing Wave", me, crit.unit,
        string.format("Healing Wave on %s at %.0f%% (under %d%%)", heal_name(crit), crit.hp, H.SHAMAN_CRIT_HP)) then
        return true
    end

    -- 2. CHAIN_MIN+ under 60 % within CHAIN_YD of one another: Chain Heal on the
    --    one with the most hurt neighbours (it jumps from there), ties to the most hurt
    local hurt = {}
    for _, p in ipairs(pool) do
        if p.hp < H.SHAMAN_LOW_HP then hurt[#hurt + 1] = p end
    end
    if #hurt >= H.CHAIN_MIN then
        local best, best_n, best_hp = nil, 0, nil
        for i = 1, #hurt do
            local a = hurt[i]
            if a.pos then
                local n = 1
                for j = 1, #hurt do
                    if j ~= i then
                        local g = heal_gap(a.pos, hurt[j].pos)
                        if g and g <= H.CHAIN_YD then n = n + 1 end
                    end
                end
                if n >= H.CHAIN_MIN and (n > best_n or (n == best_n and best_hp and a.hp < best_hp)) then
                    best, best_n, best_hp = a, n, a.hp
                end
            end
        end
        if best and H.cast("Chain Heal", me, best.unit,
            string.format("Chain Heal on %s at %.0f%% (%d under %d%% within %d yd)", heal_name(best), best.hp,
                best_n, H.SHAMAN_LOW_HP, H.CHAIN_YD)) then
            return true
        end
    end

    -- 3. anyone under 60 %: Lesser Healing Wave (the cheap fast one)
    local low, low_hp = nil, H.SHAMAN_LOW_HP
    for _, p in ipairs(pool) do
        if p.hp < low_hp then low, low_hp = p, p.hp end
    end
    if low and H.cast("Lesser Healing Wave", me, low.unit,
        string.format("Lesser Healing Wave on %s at %.0f%% (under %d%%)", heal_name(low), low.hp, H.SHAMAN_LOW_HP)) then
        return true
    end
    return false
end

--- 2.20.0: heal the H.heal_pick unit (in combat as well). True when a heal went out.
function H.heal_raid(ctx)
    local me = ctx.me
    if ctx.moving or H.casting(me) then return false end
    if H.shaman_heal(ctx) then return true end          -- 2.45.0: the Shaman's own rules first
    local best, best_hp, self = H.heal_pick(ctx)
    if not best then return false end
    local target = self and nil or best
    for _, name in ipairs(HEALS_BY_CLASS_REF[m(me, "get_class")] or {}) do
        if H.cast(name, me, target, string.format("heal %s at %.0f%% (nothing attackable)",
            tostring(m(best, "get_name") or "?"), best_hp)) then
            return true
        end
    end
    return false
end

-- 2.21.0 COOLDOWN TRACKER (user: "Use this API for combat logic, any player class"):
--   * BURST TIMING: while the target still has a major defensive off cooldown
--     (cooldown_tracker:has_any_relevant_defensive_up) and is above BURST_EXPOSED_HP %,
--     burst cooldowns / trinkets / racials wait up to DEF_WAIT_S of that engagement - a
--     burst into a fresh Divine Shield / Ice Block is wasted. Every class (H.burst_ok).
--   * KICKS: the fake-cast (H.fake_cast, every class) baits only an enemy whose interrupt
--     is really off cooldown (has_any_kick_up), in its kick range, with us targeted.
H.DEF_WAIT_S, H.BURST_EXPOSED_HP = 6, 50
local engaged = {}                  -- target guid -> first seen as the target
-- 2.48.0: the Drums of Battle went out for THIS fight (cleared out of combat)
local drums_fight = false
-- 2.49.0: the Alliance Battle Standard went down for THIS fight (cleared out of combat)
local standard_fight = false
--- May the burst go now on ctx.target?
function H.burst_ok(ctx)
    local tgt = ctx and ctx.target
    if not tgt then return true end
    if H.hp(tgt) <= H.BURST_EXPOSED_HP then return true end
    local g = tostring(m(tgt, "get_guid"))
    local t = ctx.now or 0
    if not engaged[g] or t - engaged[g] > 60 then engaged[g] = t end
    local sn = sense_lib()
    local up = nil
    if sn and type(sn.defensive_up) == "function" then up = sn.defensive_up(tgt) end
    if up == true and t - engaged[g] < H.DEF_WAIT_S then
        H.log("def_wait_" .. g, 5, "burst held: %s still has a defensive cooldown (up to %d s)",
            tostring(m(tgt, "get_name") or "?"), H.DEF_WAIT_S)
        return false
    end
    return true
end
--- 2.21.0: does the enemy still have a major defensive? (nil: unknown)
function H.defensive_up(u)
    local sn = sense_lib()
    if not sn or type(sn.defensive_up) ~= "function" then return nil end
    return sn.defensive_up(u)
end

H.KICK_RANGE = { [4] = 6, [1] = 6, [7] = 20, [8] = 30, [5] = 20 }   -- Kick, Pummel, Earth Shock, Counterspell, Silence
--- An enemy that could kick our cast now: in its kick range, us targeted, its interrupt
--- off cooldown (the tracker; unknown counts as up). The row, or nil.
function H.kick_threat(ctx)
    local me = ctx.me
    local sn = sense_lib()
    for _, e in ipairs(ctx.enemies or {}) do
        local kr = H.KICK_RANGE[e.class_id]
        if kr and e.dist <= kr and follow.same(m(e.unit, "get_target"), me) then
            local up = nil
            if sn and type(sn.kick_up) == "function" then up = sn.kick_up(e.unit, me) end   -- (false must stay false)
            if up ~= false then return e end
        end
    end
    return nil
end
--- Never cancel a cast merely because an enemy is in interrupt/melee range.
--- Kept as the shared rotation hook so every caster follows the same policy.
function H.fake_cast(ctx)
    return false
end

--- Ready to cast `name` at `target` (nil = self)?
--- spellcheck.can_cast only refuses a confirmed cooldown (it never stalls a
--- PvE rotation), so PvP adds the checks a target needs: in range (max range
--- + the target's radius) and enough mana / rage / energy.
--- 2.0.3: NO line-of-sight query (a ray against another player's model - the
--- crash class of 2026-10-11) and skip_los for spell_helper: the client
--- itself refuses a cast without line of sight.
--- 2.60.0 (session log 2026-10-28, 46:24: "[ERR] [Auto BG] update error:
--- be freed between the object-manager scan that built the enemy list and the
--- native that is handed it later in the same tick - a player leaving the
--- battleground, a corpse despawning. Every read in this product goes through
--- follow.m, which pcalls, so a stale READ is harmless; what throws is passing
--- the freed object on to a native. AGENTS.md: is_valid() before any other
--- method on a stored unit - so it is checked here, at the last moment before
--- anything native sees it, and in H.cast below.
---
--- The line number in that error is always 1 (the build is obfuscated) and the
--- file is only the tick's entry point, so the throw could not be placed from
--- the log. These two guards cover the path it has to have taken.
local function unit_gone(u)
    if u == nil then return false end
    return m(u, "is_valid") ~= true
end
H._unit_gone = unit_gone

function H.ready(name, me, target, rank)
    local id = (rank and H.rank_id(name, rank)) or H.id(name)       -- 3.15.0: a fixed rank
    if not id or not H.cooldown_ready(id) then return nil end
    if unit_gone(me) or unit_gone(target) then return nil end       -- 2.60.0
    local self = target == nil or follow.same(target, me)
    if spellcheck.can_afford(me, id) == false then return nil end
    if not spellcheck.can_cast(id, me, target or me, { self = self, skip_los = true }) then return nil end
    if not self then
        local r = H.max_range(id)
        local d = follow.dist(me, target)
        if r and d and d > r + (m(target, "get_bounding_radius") or 0) + 0.5 then return nil end
        if not H.in_sight(me, target, id) then return nil end      -- 2.1.0
        if m(me, "can_attack", target) == true and H.immune(target) then return nil end   -- 2.2.0
    end
    return id
end

--- 2.14.0 (review): core.input.cast_target_spell / use_item return false when the client
--- refused. pcall alone reported every refusal as sent, and a refused Heroism / Elemental
--- Mastery was then held for its whole cooldown. nil counts as sent (a client that does
--- not return the boolean).
function H.sent(fn, ...)
    local kind = fn == core.input.use_item and "item" or "spell"
    return require("actions").send(kind, select(1, ...), fn, ...)
end

--- Cast `name` at `target` (nil = self). True when sent.
--- 3.15.0: `rank` (optional) casts that learned rank (H.rank_id), else the best one.
function H.cast(name, me, target, why, rank)
    -- 2.13.4: no spell in Ghost Wolf form (the game refuses it) - mount.dismount leaves the
    -- form when a fight starts. 2.14.0: Travel Form / Aquatic Form too.
    if name ~= "Ghost Wolf" then
        local mt = package.loaded["mount"]
        local gate = mt and (mt.in_travel_form or mt.in_wolf)
        if type(gate) == "function" and gate(me) then return false end
    end
    local id = H.ready(name, me, target, rank)
    if not id then return false end
    -- 2.60.0: re-checked here as well - H.ready's own checks sit between the two
    -- and any of them can be the tick where the unit goes away.
    if unit_gone(me) or unit_gone(target) then return false end
    if not H.sent(core.input.cast_target_spell, id, target or me) then return false end
    pcall(spellcheck.cast_done, id)
    used[id] = now_s()
    if target and not follow.same(target, me) then H.last_target_guid = m(target, "get_guid") end
    H.last = name
    local okt, t = pcall(core.time)
    H.last_t = okt and t or 0
    ilog.write("cast_" .. name, 1.5, "cast %s%s%s", name,
        target and not follow.same(target, me) and (" -> " .. tostring(m(target, "get_name") or "?")) or "",
        why and ("  (" .. why .. ")") or "")
    return true
end

-- --------------------------------------------------------------- auras ---
-- 2.13.8: buff_manager is not loaded - its cache keeps casters and raw aura
-- pointers of battleground units across frames (sense.TRACKING, the crash after
-- leave_battlefield); the unit's own get_buffs / get_debuffs answer alone.
local buff_manager = nil

local function aura_list(u, debuffs)
    local list = m(u, debuffs and "get_debuffs" or "get_buffs")
    return type(list) == "table" and list or {}
end

--- buff_manager cache when the unit's own aura list did not name it.
local function aura_from_cache(u, name, debuffs)
    if not buff_manager or not u then return nil end
    local fn = debuffs and buff_manager.get_debuff_cache or buff_manager.get_buff_cache
    if type(fn) ~= "function" then return nil end
    local ok, cache = pcall(fn, buff_manager, u, 200)
    if not ok or type(cache) ~= "table" then return nil end
    for i = 1, #cache do
        local a = cache[i]
        if type(a) == "table" and H.LOC.aura_name(a) == name and a.is_active ~= false then return a end
    end
    return nil
end

--- The aura named `name` (exact) on `u`.
--- 2.0.3: the aura's caster object is never read (a stale native pointer once
--- the caster leaves); `mine` / `me` are accepted and ignored - in a
--- battleground "a Flame Shock is already on it" is the useful answer anyway.
--- 2.65.0: is a temporary enchant on the main hand (slot 16) right now? true /
--- false, or nil when the client cannot say. item_enchant_expiration is the
--- time left in ms, 0 without one.
function H.imbue_up(me)
    local row = m(me, "get_item_at_inventory_slot", 16)
    local item = type(row) == "table" and row.object or nil
    if not item then return nil end
    local ok, ms = pcall(function() return item:item_enchant_expiration() end)
    if not ok or type(ms) ~= "number" then return nil end
    return ms > 0
end

function H.aura(u, name, debuffs, mine, me)
    for _, a in ipairs(aura_list(u, debuffs)) do
        if type(a) == "table" and H.LOC.aura_name(a) == name then return a end
    end
    return aura_from_cache(u, name, debuffs)
end

--- Any aura of `u` whose name is a key of `set`.
function H.any_aura(u, set, debuffs)
    for _, a in ipairs(aura_list(u, debuffs)) do
        if type(a) == "table" and set[H.LOC.aura_name(a)] then return a end
    end
    return nil
end

function H.hp(u)
    local h, mx = m(u, "get_health"), m(u, "get_max_health")
    if type(h) == "number" and type(mx) == "number" and mx > 0 then return h * 100 / mx end
    return 100
end

function H.casting(u)
    return m(u, "is_casting_spell") == true or m(u, "is_channelling_spell") == true
end

--- What `u` is casting: spell name, interruptible, aimed at `who`.
function H.cast_info(u, who)
    if not H.casting(u) then return nil end
    local id = m(u, "get_active_spell_id") or m(u, "get_active_channel_spell_id")
    local name = id and H.LOC.spell_name(id) or nil
    local tgt = m(u, "get_active_spell_target")
    return {
        id = id, name = type(name) == "string" and name or "",
        interruptible = m(u, "is_active_spell_interruptable") ~= false,
        at_me = who ~= nil and tgt ~= nil and follow.same(tgt, who),
    }
end

H.HEAL_NAMES = {
    ["Heal"] = true, ["Lesser Heal"] = true, ["Greater Heal"] = true, ["Flash Heal"] = true,
    ["Binding Heal"] = true, ["Prayer of Healing"] = true, ["Holy Light"] = true, ["Flash of Light"] = true,
    ["Healing Touch"] = true, ["Regrowth"] = true, ["Tranquility"] = true, ["Healing Wave"] = true,
    ["Lesser Healing Wave"] = true, ["Chain Heal"] = true,
}

-- ------------------------------------------------- trinkets + Heroism ---
-- 2.0.3 (user: "Use Trinkets, Use Heroism when more than 1 target"), every
-- class, before its rotation (H.common):
--   TRINKETS (Battleground tab "Use trinkets", on): the two trinket slots
--   (13 / 14) are read every TRINKET_SCAN s; only on-use trinkets count (an
--   item spell from core.quests.get_item_spell). The PvP trinket (Insignia /
--   Medallion of the Alliance / Horde, "PvP Trinket") is used when the player
--   is crowd-controlled (loss of control, or a fear / stun / polymorph aura);
--   any other on-use trinket (2.2.4: burst) with an enemy target within casting range, off
--   cooldown (get_item_cooldown). core.input.use_item; trinkets are off the
--   global cooldown, so the rotation still casts this tick.
--   HEROISM / BLOODLUST (its Spells-tab box; Heroism 32182): 2.1.0 - more than
--   2 (3+) enemy players within casting distance (30 yd), in combat, not while
--   Exhaustion / Sated / the buff itself is up.
--   BURST (2.1.0, "Use BURST dps when attacking an enemy target"): with a
--   target in reach and in sight - on-use trinkets, the offensive racials
--   (Blood Fury, Berserking) and, in the class rotation, Elemental Mastery.
--   DRUMS OF BATTLE (item 29529, 2.1.0): used before combat starts - an enemy
--   engaged within 45 yd, the player not yet in combat, no Drums buff up,
--   the item in the bags and off cooldown.
--   PARTY HEALS (2.1.0): out of combat with no enemy target, the most hurt
--   ally within 40 yd under HEAL_BELOW % health gets the class's heal.
H.opts = { trinkets = function() return true end }
local TRINKET_SCAN = 2.0
local trinket = { t = -1e9, slots = {} }
local CC_AURAS = {
    ["Polymorph"] = true, ["Fear"] = true, ["Psychic Scream"] = true, ["Howl of Terror"] = true,
    ["Intimidating Shout"] = true, ["Seduction"] = true, ["Cheap Shot"] = true, ["Kidney Shot"] = true,
    ["Hammer of Justice"] = true, ["Blind"] = true, ["Gouge"] = true, ["Scatter Shot"] = true,
    ["Freezing Trap Effect"] = true, ["Death Coil"] = true, ["Intercept Stun"] = true, ["Concussion Blow"] = true,
    ["Bash"] = true, ["Pounce"] = true, ["Hibernate"] = true, ["Entangling Roots"] = true, ["Frost Nova"] = true,
    ["War Stomp"] = true, ["Repentance"] = true, ["Mind Control"] = true, ["Banish"] = true,
}

local function scan_trinkets(me, t)
    if t - trinket.t < TRINKET_SCAN then return end
    trinket.t = t
    for _, slot in ipairs({ 13, 14 }) do
        trinket.slots[slot] = nil
        local row = m(me, "get_item_at_inventory_slot", slot)
        local obj = type(row) == "table" and row.object or nil
        local id = obj and tonumber(m(obj, "get_item_id")) or 0
        if id > 0 then
            local ok, sp = pcall(core.quests.get_item_spell, id)
            local sname = (ok and type(sp) == "table" and type(sp.spell_name) == "string") and sp.spell_name or ""
            local sid = (ok and type(sp) == "table" and tonumber(sp.spell_id)) or 0
            if sid > 0 or sname ~= "" then
                local name = tostring(m(obj, "get_name") or ("item " .. id))
                -- 3.27.0: by spell id on a Korean client (H.LOC.name_of: 42292 = PvP Trinket), and the
                -- Insignia / Medallion item names in English or Korean (locale WORDS pvp_trinket_item)
                trinket.slots[slot] = { id = id, name = name, pvp = H.LOC.name_of(sid, sname) == "PvP Trinket"
                    or H.LOC.has_word(string.lower(name), "pvp_trinket_item") }
            end
        end
    end
end

H._scan_trinkets, H._trinket = scan_trinkets, trinket    -- 3.27.0: read by the tests

local function controlled(me)
    local loc = m(me, "get_loss_of_control_info")
    if type(loc) == "table" and loc.valid == true then return true end
    return H.any_aura(me, CC_AURAS, true) ~= nil
end
--- 3.12.0: the Mage rotation reads it (Blink out of a stun / root).
H.controlled = controlled

local function use_trinket(me, tr, why)
    local cd = m(me, "get_item_cooldown", tr.id)
    if type(cd) == "number" and cd > 0 then return false end
    if not H.sent(core.input.use_item, tr.id) then return false end
    ilog.write("trinket_" .. tr.id, 5, "trinket %s (%s)", tr.name, why)
    return true
end

--- Trinkets + Heroism / Bloodlust. True when it used the global cooldown.
function H.common(ctx)
    if not require("actions").ready("spell") then return true end
    local me, t = ctx.me, ctx.now or 0
    if m(me, "is_dead") == true or m(me, "is_ghost") == true then return false end
    local fighting = ctx.in_combat
    if H.opts.trinkets() then
        scan_trinkets(me, t)
        local cc = fighting and controlled(me)
        for _, slot in ipairs({ 13, 14 }) do
            local tr = trinket.slots[slot]
            if tr then
                if tr.pvp then
                    if cc then use_trinket(me, tr, "break crowd control") end
                elseif fighting and ctx.target and ctx.in_reach and H.burst_ok(ctx)          -- 2.21.0
                    and (type(ctx.trinket_gate) ~= "function" or ctx.trinket_gate(ctx) == true) then
                    -- 2.3.9: a class rotation may hold them for its burst (Mage)
                    use_trinket(me, tr, "burst - target in casting range")     -- 2.2.4
                end
            end
        end
    end
    -- 2.48.0 (user: "If player has 'Drums of Battle ItemID: 29529' in inventory then
    -- ALWAYS use itemID: 29529 when entering battle"): the drums used to be tried only
    -- strictly BEFORE combat and only with a target already within 45 yd, so a fight we
    -- were pulled into - ambushed, or the enemy first seen at melee range - never got
    -- them at all. The fight itself is the trigger now: before combat when we can see it
    -- coming, and otherwise on the first ticks of the fight, once per fight. H.drums
    -- still refuses when the buff is up, the item is on cooldown or it is not in the bags.
    if not ctx.me_in_combat then
        drums_fight = false                                   -- out of combat: the next fight drums again
        standard_fight = false                                -- 2.49.0: and plants a new standard
        if ctx.target and (follow.dist(me, ctx.target) or 99) <= 45 then H.drums(me, "before combat") end
    else
        if not drums_fight then
            if H.drums(me, "entering battle") then drums_fight = true end
        end
        -- 2.49.0: the Alliance Battle Standard goes down as the fight starts, once per fight
        if not standard_fight then
            if H.use_bag_item(me, H.BATTLE_STANDARD_ID, "Alliance Battle Standard (entered combat)") then
                standard_fight = true
            end
        end
    end
    -- 2.49.0: the Major Combat Mana Potion whenever mana is at or under MANA_POT_AT %
    do
        local mp = H.mana_pct(me)
        if mp <= H.MANA_POT_AT then
            H.use_bag_item(me, H.MANA_POTION_ID,
                string.format("Major Combat Mana Potion at %.0f%% mana", mp))
        end
    end
    -- Gift of the Naaru (Draenei, 28880) heals the player under GOTN_BELOW %
    -- health (35: combat DPS is not spent on a 70 % heal)
    if not H.casting(me) and H.hp(me) < H.GOTN_BELOW and not H.aura(me, "Gift of the Naaru") then
        if H.cast("Gift of the Naaru", me, nil, string.format("self heal at %.0f%%", H.hp(me))) then return true end
    end
    if not fighting or H.casting(me) then return false end
    -- 2.31.0 (Desktop\BG rotation_helpers.lua / items_db food_water.lua): a Healthstone
    -- at HEALTHSTONE_BELOW %, then the class's emergency defensive at EMERGENCY_BELOW %
    if H.hp(me) <= H.HEALTHSTONE_BELOW and H.healthstone(me) then return false end      -- off the GCD
    if H.hp(me) <= H.EMERGENCY_BELOW and H.emergency(ctx) then return true end
    -- burst: offensive racials with a target in reach and in sight
    if ctx.target and not ctx.moving and ctx.in_reach and H.burst_ok(ctx) then        -- 2.21.0
        for _, racial in ipairs({ "Blood Fury", "Berserking" }) do
            if H.cast(racial, me, nil, "burst") then return true end
        end
    end
    local near = 0
    for _, e in ipairs(ctx.enemies or {}) do if e.dist <= 30 then near = near + 1 end end
    -- 2.13.3 (guide: "use Heroism for a coordinated push, not when teammates are scattered"):
    -- also 2+ allies within 30 yd (Heroism reaches the party around us)
    local mates = 0
    for _, a in ipairs(ctx.allies or {}) do if a.dist <= 30 then mates = mates + 1 end end
    -- 2.64.1 (audit): not when the class rotation times it itself (ctx.owns_lust - Elemental,
    -- 2.50.0: only with an enemy really controlled). H.common runs BEFORE rot.tick, so this
    -- "3 enemies" lust used to go out first and the 2.50.0 rule never got a say.
    if not ctx.owns_lust and near >= 3 and mates >= 2
        and not H.aura(me, "Exhaustion", true) and not H.aura(me, "Sated", true)
        and not H.aura(me, "Heroism") and not H.aura(me, "Bloodlust") then
        if H.cast("Heroism", me, nil, near .. " enemies") or H.cast("Bloodlust", me, nil, near .. " enemies") then
            return true
        end
    end
    return false
end

H.HEROISM = { ["Heroism"] = true, ["Bloodlust"] = true, ["Blood Fury"] = true, ["Berserking"] = true }

-- 2.31.0 EMERGENCY DEFENSIVES (Desktop\BG rotation_helpers.lua "defensives", every
-- class): in combat at EMERGENCY_BELOW % health, the class's first ready one.
-- Listed ON in spells.lua PVP_ON (they were "never in the rotation").
H.EMERGENCY_BELOW, H.HEALTHSTONE_BELOW = 25, 35
H.EMERGENCY = {
    [1] = { "Last Stand", "Shield Wall" },
    [2] = { "Divine Shield", "Lay on Hands" },
    [3] = { "Feign Death" },
    [4] = { "Evasion", "Cloak of Shadows" },
    [5] = { "Desperate Prayer", "Power Word: Shield" },
    [7] = { "Shamanistic Rage" },
    [8] = { "Ice Block" },
    [9] = { "Death Coil" },
    [11] = { "Barkskin", "Frenzied Regeneration" },
}
function H.emergency(ctx)
    local me = ctx.me
    for _, name in ipairs(H.EMERGENCY[m(me, "get_class")] or {}) do
        local tgt = (name == "Death Coil") and ctx.target or nil
        if not (name == "Power Word: Shield" and (H.aura(me, "Power Word: Shield") or H.aura(me, "Weakened Soul", true)))
            and not (name == "Death Coil" and not tgt)
            and H.cast(name, me, tgt, string.format("emergency at %.0f%%", H.hp(me))) then
            return true
        end
    end
    return false
end

-- 2.31.0 HEALTHSTONES (items_db food_water.lua): best first, off cooldown, in the bags.
H.HEALTHSTONE_IDS = { 22103, 22104, 22105, 22106, 9421, 19012, 19013, 5510, 19010, 19011,
    5509, 19008, 19009, 5511, 19006, 19007, 5512, 19004, 19005 }
local stone_t = -1e9
function H.healthstone(me)
    local t = now_s()
    if t - stone_t < 1 then return false end
    stone_t = t
    for _, id in ipairs(H.HEALTHSTONE_IDS) do
        if H.bag_has(id) then
            local cd = m(me, "get_item_cooldown", id)
            if type(cd) == "number" and cd > 0 then return false end      -- they share one cooldown
            if not H.sent(core.input.use_item, id) then return false end
            ilog.write("healthstone", 5, "Healthstone at %.0f%% health", H.hp(me))
            return true
        end
    end
    return false
end

-- 2.31.0 MELEE AUTO ATTACK (Desktop\BG rotation_helpers.lua start_auto): a melee
-- character with nothing to press (a warrior at 0 rage) never swung - the game
-- only starts the auto attack with a melee ability. Started at the target within
-- melee reach, never when it is already on (is_auto_attacking: "Attack" pressed
-- again would switch it OFF), never stealthed, once a second at most.
local auto_t = -1e9
local aa_mod = nil
function H.melee_auto(ctx)
    local me, t = ctx.me, ctx.target
    if not t or m(me, "is_auto_attacking") == true then return false end
    if H.aura(me, "Stealth") or H.aura(me, "Prowl") then return false end
    local now = now_s()
    if now - auto_t < 1 then return false end
    local d = follow.dist(me, t)
    -- 3.11.1 (API audit): game_object:get_melee_reach(target) (core 2.186+) is the client's own
    -- reach, both units' combat reach included; the old "5 + its radius" when it does not answer
    local reach = m(me, "get_melee_reach", t)
    if type(reach) ~= "number" or reach <= 0 then reach = 5 + (m(t, "get_bounding_radius") or 0) end
    if not d or d >= reach then return false end
    if not follow.same(m(me, "get_target"), t) then return false end
    if aa_mod == nil then
        local ok, a = pcall(require, "common/utility/auto_attack_helper")
        aa_mod = (ok and type(a) == "table") and a or false
    end
    if not aa_mod or type(aa_mod.ATTACK_TYPE) ~= "table" then return false end
    auto_t = now
    return require("actions").send("attack", m(t, "get_guid"), aa_mod.start_attack, aa_mod, t, aa_mod.ATTACK_TYPE.MELEE)
end

-- Drums of Battle (29529)
H.DRUMS_ID = 29529
local drums_t = -1e9
local function bag_has(id)
    local ok, ih = pcall(require, "common/utility/inventory_helper")
    if not ok or type(ih) ~= "table" or type(ih.get_character_bag_slots) ~= "function" then return false end
    local okb, slots = pcall(function() return ih:get_character_bag_slots() end)
    if not okb or type(slots) ~= "table" then return false end
    for i = 1, #slots do
        local s = slots[i]
        if s and s.item and m(s.item, "get_item_id") == id then return true end
    end
    return false
end
H.bag_has = bag_has
--- A rate-limited log line for the rotations.
function H.log(key, gap, fmt, ...) ilog.write(key, gap, fmt, ...) end

function H.drums(me, why)
    local t = now_s()
    if t - drums_t < 3 then return false end
    drums_t = t
    if H.aura(me, "Drums of Battle") then return false end
    local cd = m(me, "get_item_cooldown", H.DRUMS_ID)
    if type(cd) == "number" and cd > 0 then return false end
    if not bag_has(H.DRUMS_ID) then return false end        -- not carried: nothing to do
    if not H.sent(core.input.use_item, H.DRUMS_ID) then return false end
    ilog.write("drums", 10, "Drums of Battle (%s)", tostring(why or "entering battle"))
    return true
end
--- 2.48.0: the tests read / clear the per-fight flag.
function H.drums_used() return drums_fight end
function H.drums_reset() drums_fight = false end

-- 2.49.0 BAG ITEMS (user 2026-10-27): "If player has 'Alliance Battle Standard itemid:
-- 18606' in inventory when player enters combat use itemid: 18606" and "if player has
-- 'Major Combat Mana Potion itemid: 31855' in inventory and player mana =< 40% then use
-- itemid: 31855". Both go through the same guards the Drums use - carried, off cooldown,
-- and a short throttle so a refusal is not retried every frame.
H.BATTLE_STANDARD_ID = 18606
H.MANA_POTION_ID = 31855
H.MANA_POT_AT = 40            -- % mana at or under which the potion is drunk
local ITEM_GAP = 3.0
local item_t = {}             -- item id -> when it was last tried

--- Mana as a percentage; 100 for a unit with no mana bar (so a rage class never drinks).
function H.mana_pct(me)
    local p, mx = m(me, "get_power", 0), m(me, "get_max_power", 0)
    if type(p) == "number" and type(mx) == "number" and mx > 0 then return p * 100 / mx end
    return 100
end

--- Use a bag item by id, with the shared guards. True when the use went out.
function H.use_bag_item(me, id, why)
    local t = now_s()
    if t - (item_t[id] or -1e9) < ITEM_GAP then return false end
    item_t[id] = t
    local cd = m(me, "get_item_cooldown", id)
    if type(cd) == "number" and cd > 0 then return false end
    if not bag_has(id) then return false end                -- not carried: nothing to do
    if not H.sent(core.input.use_item, id) then return false end
    ilog.write("item_" .. tostring(id), 10, "item %d (%s)", id, tostring(why or "used"))
    return true
end

--- 2.49.0: the tests read / clear the per-fight flag and the throttles.
function H.standard_used() return standard_fight end
function H.items_reset()
    standard_fight = false
    for k in pairs(item_t) do item_t[k] = nil end
end

-- party / raid heals out of combat
H.HEAL_BELOW = 70
H.GOTN_BELOW = 35
local HEALS_BY_CLASS = {            -- 2.9.0: also navsm's heal id list (the start hold)
    [7] = { "Lesser Healing Wave", "Healing Wave", "Chain Heal" },
    [5] = { "Flash Heal", "Greater Heal", "Heal", "Renew" },
    [2] = { "Flash of Light", "Holy Light" },
    [11] = { "Regrowth", "Healing Touch", "Rejuvenation" },
}
H.HEALS_BY_CLASS = HEALS_BY_CLASS
for k, v in pairs(HEALS_BY_CLASS) do HEALS_BY_CLASS_REF[k] = v end      -- 2.20.0
--- Out of combat: heal the most hurt ally within 40 yd. True when it cast.
function H.heal_party(ctx)
    local me = ctx.me
    if ctx.me_in_combat or ctx.target or ctx.moving or H.casting(me) then return false end
    local list = HEALS_BY_CLASS[m(me, "get_class")]
    if not list then return false end
    local best, best_hp = nil, H.HEAL_BELOW
    if H.hp(me) < best_hp then best, best_hp = me, H.hp(me) end
    for _, a in ipairs(ctx.allies or {}) do
        if a.dist <= 40 then
            local hp = H.hp(a.unit)
            if hp < best_hp then best, best_hp = a.unit, hp end
        end
    end
    if not best then return false end
    local target = follow.same(best, me) and nil or best
    for _, name in ipairs(list) do
        if H.cast(name, me, target, string.format("heal %s at %.0f%%", tostring(m(best, "get_name") or "?"), best_hp)) then
            return true
        end
    end
    return false
end

-- ------------------------------------------------------------- generic ---
local GENERIC = {}

-- 2.31.0: next-swing abilities are never GENERIC's - pressed every tick they queue and
-- un-queue the swing (rot_classes.lua presses them with a gap)
local NEXT_SWING = { ["Heroic Strike"] = true, ["Cleave"] = true, ["Maul"] = true, ["Raptor Strike"] = true }
local function first_ready(role, me, target, pred)
    for _, fam in ipairs(spells.of_role(role)) do
        if spells.enabled(fam) and not NEXT_SWING[fam.name] and (not pred or pred(fam)) then
            if H.cast(fam.name, me, target, role) then return true end
        end
    end
    return false
end

function GENERIC.tick(ctx)
    local me, t = ctx.me, ctx.target
    if H.fake_cast(ctx) then return false end                -- 2.21.0: bait a ready kick
    if H.casting(me) then return false end
    -- 2.31.0 (Desktop\BG rotation_helpers.lua heal_allies): a healing spec (Restoration
    -- Shaman here; the class rotations do their own) heals the raid before it attacks
    local okp, sp = pcall(require, "spec")
    if okp and type(sp) == "table" then
        local cid, s = sp.get(me)
        if cid == 7 and s == 3 and H.heal_raid(ctx) then return true end
    end
    -- self heal
    if ctx.in_combat and H.hp(me) < 35 and not ctx.moving then
        if first_ready("heal", me, nil, function(f) return f.heal == "direct" or f.heal == "shield" end) then return true end
    end
    -- self buffs (one group at a time)
    -- 2.31.0: an exclusive group (aspect, seal, blessing, armor, shout, shield) with one
    -- of its buffs up is done - the loop cast the group's other buffs over it (Hawk -> Cheetah)
    local buffs = spells.of_role("buff")
    local group_up = {}
    -- 2.65.0: a weapon imbue is a temporary enchant on the main hand, never an
    -- aura, so the aura test never saw it and Flametongue went out every GCD
    -- (and the loop returned before any attack). Unknown counts as up.
    if H.imbue_up(me) ~= false then group_up.imbue = true end
    for _, fam in ipairs(buffs) do
        if fam.group and H.aura(me, fam.name) then group_up[fam.group] = true end
    end
    for _, fam in ipairs(buffs) do
        if spells.enabled(fam) and not (fam.group and group_up[fam.group])
            and (fam.group == "imbue" or not H.aura(me, fam.name)) then
            if H.cast(fam.name, me, nil, "buff") then return true end
        end
    end
    if not t then return false end
    local ci = H.cast_info(t, me)
    if ci and ci.interruptible and first_ready("interrupt", me, t) then return true end
    if H.hp(t) < 25 and first_ready("execute", me, t) then return true end
    -- 2.21.0: offensive cooldowns wait while the target still has a defensive (H.burst_ok)
    if H.burst_ok(ctx) and first_ready("cooldown", me, nil, function(f) return not H.HEROISM[f.name] end) then return true end   -- H.common casts those
    if first_ready("dot", me, t, function(f) return not H.aura(t, f.name, true, true, me) end) then return true end
    if first_ready("finisher", me, t) then return true end
    if first_ready("strike", me, t) then return true end
    if not ctx.moving and first_ready("filler", me, t) then return true end
    return false
end

-- ------------------------------------------------------------ registry ---
-- 2.31.0: the class rotations of rot_classes.lua (from Desktop\BG rotation_*.lua) for
-- every spec of the classes that ran GENERIC
local CLASS_ROT = { [1] = true, [2] = true, [3] = true, [4] = true, [5] = true, [9] = true, [11] = true }
local ROTATIONS = {
    [7] = { [1] = "rot_shaman_elemental", [2] = "rot_shaman_enhancement" },
    -- 2.3.9 (user): the Arcane/Frost hybrid priority for every Mage spec
    -- 3.17.0 (user 2026-12-13): Frost has its own rotation (max range, Shatter / Fingers of Frost)
    [8] = { [1] = "rot_mage_arcane", [2] = "rot_mage_arcane", [3] = "rot_mage_frost" },
}

--- The rotation module for a class / spec, and whether it is dedicated.
function H.rotation_for(class_id, spec)
    if CLASS_ROT[class_id] then
        local ok, mod = pcall(require, "rot_classes")
        local r = ok and type(mod) == "table" and mod[class_id] or nil
        if r and type(r.tick) == "function" then return r, true, "rot_classes" end
    end
    local name = (ROTATIONS[class_id] or {})[spec]
    if name then
        local ok, mod = pcall(require, name)
        if ok and type(mod) == "table" and type(mod.tick) == "function" then return mod, true, name end
    end
    return GENERIC, false, "generic"
end

-- UI-only eligibility. Keep disabled spells visible and never change cast permissions.
function H.spell_used(fam, cid, sp)
    if not fam or not cid then return false end
    local name = fam.name
    if name == "Gift of the Naaru" or name == "Blood Fury" or name == "Berserking"
        or (cid == 7 and (name == "Heroism" or name == "Bloodlust")) then return true end
    for _, n in ipairs(H.EMERGENCY[cid] or {}) do if name == n then return true end end
    for _, n in ipairs(H.HEALS_BY_CLASS[cid] or {}) do if name == n then return true end end
    local rot = H.rotation_for(cid, sp)
    if rot.spells and rot.spells[name] then
        if cid == 1 and name == "Berserker Stance" then return sp == 2 end
        if cid == 5 and name == "Shadowform" then return sp == 3 end
        if cid == 11 and (name == "Cat Form" or name == "Dire Bear Form") then return sp == 2 end
        if cid == 11 and name == "Moonkin Form" then return sp == 1 end
        return true
    end
    -- Elemental, Enhancement, and the Mage hybrid have no generic fallback.
    if (cid == 7 and (sp == 1 or sp == 2)) or (cid == 8 and sp and sp >= 1 and sp <= 3) then return false end
    if NEXT_SWING[name] then return false end
    if fam.role == "buff" then return true end
    if fam.role == "heal" then return fam.heal == "direct" or fam.heal == "shield" end
    for _, role in ipairs(spells.ROLE_ORDER) do
        if role ~= "aoe" and fam.role == role then return true end
    end
    return false
end

H.GENERIC = GENERIC
return H
