-- ============================================================================
-- spellcheck.lua - Sylvanas spell_helper, one guarded gate for every cast
-- (Master Farmer, shared by every project)
-- ============================================================================
-- require("common/utility/spell_helper") - accessed with ":" - answers:
--   has_spell_equipped(id)                      in the spellbook
--   is_spell_on_cooldown(id)                    on cooldown
--   is_spell_in_range(id, target, src, dst)     in range
--   is_spell_within_angle(id, caster, target, cpos, tpos)
--   is_spell_in_line_of_sight(id, caster, target)
--   is_spell_in_line_of_sight_position(id, caster, pos)
--   get_spell_cost(id) / can_afford_spell(unit, id, costs)
--   is_spell_castable(id, caster, target, skip_facing, skip_range)
--   is_spell_castable_position(id, caster, target, pos, skip_facing, skip_range)
--
-- M.can_cast / M.can_cast_at are the gate the cast paths call before a cast:
-- is_spell_castable answers for line of sight, cooldown, cost, range and
-- facing in one call (self casts skip facing and range).
--
-- NEVER A STALL (2.250.0). A "no" blocks only a spell the client confirms is
-- on cooldown. Missing helper, an error or any other refusal answers "yes"
-- (logged once per spell and reason) - the cast path's own izi checks run.
-- ============================================================================

local M = {}


local helper = nil           -- spell_helper, false when it cannot be loaded
local streak = {}            -- id -> { n, t }
local logger = nil

local function now()
    local ok, izi = pcall(require, "common/izi_sdk")
    if ok and type(izi) == "table" and type(izi.now) == "function" then
        local ok2, t = pcall(izi.now)
        if ok2 and type(t) == "number" then return t end
    end
    local ok3, ms = pcall(function() return core.game_time() end)
    if ok3 and type(ms) == "number" then return ms / 1000 end
    -- 0.1.34 (audit API-05): no os library - core.time() (seconds since injection) is the last fallback
    local ok4, s = pcall(function() return core.time() end)
    if ok4 and type(s) == "number" then return s end
    return 0
end

local function log(fmt, ...)
    local ok, msg = pcall(string.format, fmt, ...)
    if not ok then return end
    if logger then
        pcall(logger, msg)
        return
    end
    local ok_e, el = pcall(require, "errorlog")
    if ok_e and type(el) == "table" and type(el.trail) == "function" then
        pcall(el.trail, "spellcheck", "%s", msg)
    else
        pcall(function() require("actlog").console("[spellcheck] " .. msg) end)
    end
end

--- Where to send the "keeps refusing" line (default core.log).
function M.set_logger(fn)
    logger = type(fn) == "function" and fn or nil
end

--- The spell_helper module, or nil.
function M.helper()
    if helper == nil then
        local ok, h = pcall(require, "common/utility/spell_helper")
        helper = (ok and type(h) == "table") and h or false
    end
    return helper or nil
end

--- A spell id from a number or an izi spell (sp:id()).
function M.id_of(x)
    if type(x) == "number" then return x end
    if type(x) == "table" then
        if type(x.id) == "function" then
            local ok, v = pcall(x.id, x)
            if ok and type(v) == "number" then return v end
        elseif type(x.id) == "number" then
            return x.id
        end
    end
    return nil
end

local function ask(name, ...)
    local h = M.helper()
    if not h or type(h[name]) ~= "function" then return nil end
    local ok, v = pcall(h[name], h, ...)
    if ok then return v end
    return nil
end

-- ----------------------------------------------------------------------------
-- The individual checks (nil = could not be answered)
-- ----------------------------------------------------------------------------
function M.has(spell) return ask("has_spell_equipped", M.id_of(spell)) end
function M.on_cooldown(spell) return ask("is_spell_on_cooldown", M.id_of(spell)) end
function M.in_range(spell, target, src, dst) return ask("is_spell_in_range", M.id_of(spell), target, src, dst) end
function M.within_angle(spell, caster, target, cpos, tpos)
    return ask("is_spell_within_angle", M.id_of(spell), caster, target, cpos, tpos)
end
-- 2.311.0: in_los / in_los_position removed - spell_helper traces a ray for them
function M.cost(spell) return ask("get_spell_cost", M.id_of(spell)) end
function M.can_afford(unit, spell)
    local id = M.id_of(spell)
    local costs = ask("get_spell_cost", id)
    if type(costs) ~= "table" then return nil end
    return ask("can_afford_spell", unit, id, costs)
end

local function pos_of(u)
    if not u or type(u.get_position) ~= "function" then return nil end
    local ok, p = pcall(u.get_position, u)
    if ok then return p end
    return nil
end

--- Which check failed, for the log line.
function M.why(spell, caster, target, pos)
    if M.has(spell) == false then return "not in the spellbook" end
    if M.on_cooldown(spell) == true then return "on cooldown" end
    if caster and M.can_afford(caster, spell) == false then return "not enough resource" end
    if target and target ~= caster then
        local cp, tp = pos_of(caster), pos or pos_of(target)
        if cp and tp and M.in_range(spell, target, cp, tp) == false then return "out of range" end
        -- 2.311.0: no line-of-sight query here (spell_helper traces a ray)
        if cp and tp and not pos and M.within_angle(spell, caster, target, cp, tp) == false then
            return "not facing"
        end
    end
    return "not castable now (moving / casting / unusable)"
end

-- ----------------------------------------------------------------------------
-- The gate
-- ----------------------------------------------------------------------------
-- 2.250.0: THE HELPER ADVISES, THE CLIENT DECIDES. A Rogue on 2.246-2.249
-- cast nothing: spell_helper refused its strikes for reasons the client did
-- not share, each refusal put the spell on the rotation's 1-2 s fail gap, and
-- the "let it through after ~10 s" bypass needed 40 refusals - a minute or
-- more per spell, long after every fight was over. Now a refusal blocks only
-- when the CLIENT confirms the spell is on cooldown
-- (core.spell_book.get_spell_cooldown); any other disagreement is logged once
-- per spell and reason (DISAGREE_LOG_GAP) and the cast path's own izi checks
-- decide.
local DISAGREE_LOG_GAP = 120
local disagree_t = {}        -- "id|why" -> time logged

local function native_cooldown(id)
    local ok, cd = pcall(function() return core.spell_book.get_spell_cooldown(id) end)
    if ok and type(cd) == "number" then return cd > 0 end
    return nil
end

local function verdict(id, answer, why_fn)
    if answer ~= false then
        if answer == true then streak[id] = nil end
        return true, nil
    end
    local why = tostring(why_fn())
    if why == "on cooldown" and native_cooldown(id) ~= false then
        return false, "cooldown"
    end
    local key = tostring(id) .. "|" .. why
    local t = now()
    if t - (disagree_t[key] or -1e9) >= DISAGREE_LOG_GAP then
        disagree_t[key] = t
        log("spell %d: spell_helper says no (%s) - left to the cast's own checks", id, why)
    end
    return true, "helper_disagrees"
end

--- May `spell` (id or izi spell) be cast at `target` now?
--- opts: self (skip facing and range), skip_facing, skip_range, skip_los.
--- Returns ok, reason - reason is nil, "cooldown" (refused) or "helper_disagrees" (let through).
function M.can_cast(spell, caster, target, opts)
    local id = M.id_of(spell)
    if not id or not caster then return true, nil end
    opts = opts or {}
    target = target or caster
    local self_cast = opts.self == true or target == caster
    local skip_facing = opts.skip_facing == true or self_cast
    local skip_range = opts.skip_range == true or self_cast
    -- 2.311.0: never the helper's line-of-sight trace (skip_los always)
    local answer = ask("is_spell_castable", id, caster, target, skip_facing, skip_range,
        nil, nil, nil, true)
    return verdict(id, answer, function() return M.why(id, caster, target) end)
end

--- May `spell` be cast at the position `pos` now (ground spells)?
function M.can_cast_at(spell, caster, target, pos, opts)
    local id = M.id_of(spell)
    if not id or not caster or not pos then return true, nil end
    opts = opts or {}
    local answer = ask("is_spell_castable_position", id, caster, target or caster, pos,
        opts.skip_facing ~= false, opts.skip_range == true, nil, nil, nil, nil, true)
    return verdict(id, answer, function() return M.why(id, caster, target, pos) end)
end

--- A cast went out: the refusal streak starts again.
function M.cast_done(spell, target)
    local id = M.id_of(spell)
    if id then streak[id] = nil end
    -- the last spell sent (class retreat rules read it: movement.note_spell)
    local mv = package.loaded["movement"]
    if id and type(mv) == "table" and type(rawget(mv, "note_spell")) == "function" then pcall(mv.note_spell, id, target) end
end

-- ----------------------------------------------------------------------------
-- Gated izi casts: the same call and the same answer as sp:cast_safe /
-- sp:cast / sp:cast_position, after the spell_helper gate. A refusal answers
-- false, { reason = "spell_helper" } without touching the spell queue.
-- ----------------------------------------------------------------------------
local function local_player()
    local ok, p = pcall(function() return core.object_manager.get_local_player() end)
    if ok then return p end
    return nil
end

local function same(a, b)
    if a == nil or b == nil then return false end
    if a == b then return true end
    local ok1, g1 = pcall(function() return a:get_guid() end)
    local ok2, g2 = pcall(function() return b:get_guid() end)
    return ok1 and ok2 and g1 ~= nil and g1 == g2
end

local function gate_unit(sp, target, opts)
    local me = local_player()
    if not me then return true end
    local o = type(opts) == "table" and opts or {}
    return (M.can_cast(sp, me, target or me, {
        self = target == nil or same(target, me),
        skip_facing = o.skip_facing == true,
        skip_range = o.skip_range == true,
        skip_los = o.check_los == false,
    }))
end

local REFUSED = { reason = "spell_helper" }

-- ----------------------------------------------------------------------------
-- 2.312.0: CORE API CASTS AND ITEM USES (the Slave Pens correction). Slave
-- Pens stopped crashing once its izi spell / item / spell-queue calls were
-- replaced by the core API ("Use Core API and not IZI"); the drink crashes
-- were inside an izi item use, the step-37 crashes inside an izi cast. The
-- same is done here: a cast is checked with core.spell_book and sent with
-- core.input.cast_target_spell / cast_position_spell, an item with
-- core.input.use_item. No line-of-sight ray anywhere; the game refuses what
-- it will not cast and says why (UI_ERROR_MESSAGE, events.lua).
-- ----------------------------------------------------------------------------
local function call(fn, ...)
    if type(fn) ~= "function" then return nil end
    local ok, r = pcall(fn, ...)
    if ok then return r end
    return nil
end

local function busy(p)
    return call(p.is_casting_spell, p) == true or call(p.is_channelling_spell, p) == true
end

local CORE_REFUSED = { reason = "core" }
local CORE_SENT = { reason = "core_sent" }

--- Learned (either core answer), usable, off cooldown, not casting, and in
--- range of `target` when it is not the player. Returns ok, why.
M.STILL_S = 0.3                -- 1.2.42: seconds a cast-time spell waits after the player last moved
M.STUN_ERR_S = 0.6             -- 0.1.66: s after the client's "while stunned" during which nothing is cast
M.MOVE_ERR_S = 0.5             -- 0.1.66: s after the client's "while moving" during which no cast-time spell is sent
M.FACE_ERR_S = 0.6             -- 0.1.70: s after the client's facing refusal during which nothing is cast at another unit
local LOC_TYPES = nil          -- 0.1.66: loss-of-control types that stop every cast (enums.loss_of_control_type)

--- 0.1.66: the player cannot act - game_object:get_loss_of_control_info() valid with a stun / fear / confuse / charm /
--- possess type, or the client refused a cast "while stunned" in the last STUN_ERR_S.
function M.lost_control(me)
    local ev = package.loaded["events"]
    local at = type(ev) == "table" and type(ev.stun_error_at) == "function" and ev.stun_error_at() or nil
    if type(at) == "number" and (now() - at) < M.STUN_ERR_S then return true end
    if LOC_TYPES == nil then
        LOC_TYPES = false
        local ok, enums = pcall(require, "common/enums")
        local t = ok and type(enums) == "table" and enums.loss_of_control_type or nil
        if type(t) == "table" then
            LOC_TYPES = {}
            for _, k in ipairs({ "STUN", "STUN_MECHANIC", "FEAR", "FEAR_MECHANIC", "CONFUSE", "CHARM", "POSSES" }) do
                if type(t[k]) == "number" then LOC_TYPES[t[k]] = true end
            end
        end
    end
    if not LOC_TYPES or not me then return false end
    local info = call(me.get_loss_of_control_info, me)
    return type(info) == "table" and info.valid == true and LOC_TYPES[info.type] == true
end
--- 0.1.70: the client refused a cast / swing for facing in the last FACE_ERR_S (events.face_error_since).
function M.facing_refused()
    local ev = package.loaded["events"]
    if type(ev) ~= "table" or type(ev.face_error_since) ~= "function" then return false end
    local ok, r = pcall(ev.face_error_since, now() - M.FACE_ERR_S)
    return ok and r == true
end
function M.core_castable(id, target, opts)
    local me = local_player()
    if not id or not me then return false, "no player" end
    local o = type(opts) == "table" and opts or {}
    local sb = core.spell_book
    if type(sb) ~= "table" then return false, "no spell_book" end
    -- duplicate (audit D1): spell known -> spellbook.id_in_book is the copy to keep
    if call(sb.is_spell_learned, id) == false and call(sb.has_spell, id) == false then
        return false, "not learned"
    end
    if call(sb.is_usable_spell, id) == false then return false, "not usable" end
    local cd = tonumber(call(sb.get_spell_cooldown, id)) or 0
    if cd > 0.05 and o.skip_gcd ~= true then return false, "cooldown" end
    if o.skip_casting ~= true and busy(me) then return false, "casting" end
    -- 1.2.48: "Can't do that while stunned" (43 in the logs): a stunned player casts nothing
    if call(me.is_stunned, me, 0) == true then return false, "stunned" end
    -- 0.1.66: is_stunned missed the stuns of the 2026-12-09 log (54 refusals) - the game's loss-of-control state and its own
    -- "while stunned" refusal count too
    -- 0.1.77: a break usable under the effect it removes (Will of the Forsaken under a fear) passes opts.under_cc
    if o.under_cc ~= true and M.lost_control(me) then return false, "stunned" end
    -- 0.1.77 (plan section 2): the player's control state (combatcheck.cast_blocked): unable to act (a break with
    -- opts.under_cc goes on), a school lock covering this spell's school, a silence for a non-Physical spell
    do
        local ck = package.loaded["combatcheck"]
        if type(ck) == "table" and type(ck.cast_blocked) == "function" then
            local okb, why = pcall(ck.cast_blocked, me, id, o)
            if okb and why then return false, why end
        end
    end
    if target and not same(target, me) and o.skip_range ~= true
        and call(sb.is_spell_in_range, id, target, me) == false then
        return false, "out of range"
    end
    -- 1.2.35: no wasted casts the client refuses ("Can't do that while moving",
    -- "Your target is dead"): a cast-time spell waits until the player stands
    -- still; a dead target is never cast on. opts.allow_moving skips the first.
    if o.allow_moving ~= true then
        local ct = tonumber(call(sb.get_spell_cast_time, id)) or 0
        local moving = call(me.is_moving, me) == true
        -- 2026-12-05 (Polestar Party logs): a channel (Evocation 12051) and the wand (Shoot 5019) report cast time 0
        -- and went out on the move: "Can't do that while moving" with gate ct 0, moving true. opts.stand = true holds
        -- such a spell to the same rule as a cast-time spell.
        local still = ct > 0 or o.stand == true
        -- 1.2.42: the 08:46 log had 7 "Can't do that while moving" errors and not one "core: moving" refusal: is_moving
        -- answered false the moment after the walk stopped. A cast-time spell also waits STILL_S after anything moved
        -- the player (movement.recently_moved: AXIOM walk, Simple Movement turn, the client's is_moving).
        local recent = false
        if still then
            local okm, mv = pcall(require, "movement")
            recent = okm and type(mv) == "table" and type(mv.recently_moved) == "function" and mv.recently_moved(M.STILL_S) == true
        end
        -- 0.1.66 (log 2026-12-09: 58 x Frostbolt "Can't do that while moving" with moving and recent both false - a sight walk
        -- was sent 0.6 s before and had not ended): a walk of ours still pending, or the client's own "while moving" refusal in
        -- the last MOVE_ERR_S, holds a cast-time spell too
        local pending = false
        if still and not moving and not recent then
            local okm, mv = pcall(require, "movement")
            pending = okm and type(mv) == "table" and type(mv.walk_pending) == "function" and mv.walk_pending(3) == true
            if not pending then
                local ev = package.loaded["events"]
                local at = type(ev) == "table" and type(ev.move_error_at) == "function" and ev.move_error_at() or nil
                pending = type(at) == "number" and (now() - at) < M.MOVE_ERR_S
            end
        end
        M.last_try = { id = id, ct = ct, moving = moving, recent = recent, stand = o.stand == true, pending = pending }
        if still and (moving or recent or pending) then return false, "moving" end
    end
    -- 0.1.70 (log 2026-12-10 16:50, a mage fighting a Young Wetlands Crocolisk under water at 0-1 yd): 57 "Target needs to be
    -- in front of you." in 20 s - Frostbolt / Arcane Missiles sent every 0.3 s while the look-at had not turned the player yet.
    -- After the client's facing refusal a spell at another unit waits FACE_ERR_S, the time movement/facing needs to turn.
    if target and not same(target, me) and M.facing_refused() then return false, "facing" end
    if target and not same(target, me) and call(target.is_dead, target) == true then
        return false, "target dead"
    end
    return true, nil
end

--- Cast `sp` (izi spell or id) at `target` (the player when nil) - core API.
function M.core_cast(sp, target, opts)
    local id = M.id_of(sp)
    local me = local_player()
    local t = target or me
    if not id or not t then return false, CORE_REFUSED end
    local ok, why = M.core_castable(id, t, opts)
    if not ok then return false, { reason = "core: " .. tostring(why) } end
    do local fr = package.loaded["actlog"] if fr then fr.note("cast", id) end end 
    if call(core.input.cast_target_spell, id, t) == true then return true, CORE_SENT end
    return false, CORE_REFUSED
end

--- Cast a ground spell at `pos` - core API.
function M.core_cast_position(sp, pos, opts)
    local id = M.id_of(sp)
    if not id or not pos then return false, CORE_REFUSED end
    local ok, why = M.core_castable(id, nil, opts)
    if not ok then return false, { reason = "core: " .. tostring(why) } end
    do local fr = package.loaded["actlog"] if fr then fr.note("cast_pos", id) end end 
    if call(core.input.cast_position_spell, id, pos) == true then return true, CORE_SENT end
    return false, CORE_REFUSED
end

--- Use item `item` (izi item or id) on the player - core API. Not while
--- casting, and not while moving unless opts.skip_moving (food and drink
--- cannot be used on the move), as Slave Pens' coreapi.lua.
-- PQ 0.1.102 / PP 0.2.91 (party log 2026-12-14 22:06:16-22:06:28: the level 32 leader at 34 % health got "Your level is too
-- low to use that item" (ERR_SCALING_STAT_ITEM_LEVEL_TOO_LOW) 116 times in 12 s - izi.best_health_potion_id named a potion
-- above its level and healing.lua used it every tick). An item the client refuses within ITEM_REFUSE_S of its use, for its
-- level or as unusable, is not used again for ITEM_BAN_S (said once); one item is used at most every ITEM_GAP_S.
M.ITEM_REFUSE_S, M.ITEM_BAN_S, M.ITEM_GAP_S = 1.0, 1800, 1.0
M.ITEM_REFUSALS = { "level is too low", "too low to use", "can't use that item", "cannot use that item", "you can't use that",
    "requires level" }
M.item_ban, M.item_last = {}, nil

local function item_refused(t)
    local last = M.item_last
    if not last then return end
    local okE, ev = pcall(require, "events")
    if not okE or type(ev) ~= "table" or type(ev.last_ui_error) ~= "function" then return end
    local okL, text, at = pcall(ev.last_ui_error)
    if not okL or type(text) ~= "string" or type(at) ~= "number" then return end
    if at < last.t or at - last.t > M.ITEM_REFUSE_S then return end
    local low = text:lower()
    for _, k in ipairs(M.ITEM_REFUSALS) do
        if low:find(k, 1, true) then
            M.item_ban[last.id] = t + M.ITEM_BAN_S
            M.item_last = nil
            pcall(function() require("errorlog").trail("spell", "item %d refused by the client (%s) - not used for %d s",
                last.id, text, M.ITEM_BAN_S) end)
            return
        end
    end
end

function M.item_banned(id)
    local u = M.item_ban[id]
    return type(u) == "number" and u > now()
end

function M.use_item(item, opts)
    local id = M.id_of(item)
    local me = local_player()
    if not id or not me then return false end
    local t = now()
    item_refused(t)
    if M.item_banned(id) then return false end
    local last = M.item_last
    if last and last.id == id and t - last.t < M.ITEM_GAP_S and t >= last.t then return false end
    local o = type(opts) == "table" and opts or {}
    if busy(me) then return false end
    if o.skip_moving ~= true and call(me.is_moving, me) == true then return false end
    local okc, cd = pcall(me.get_item_cooldown, me, id)
    if okc and type(cd) == "number" and cd > 0 then return false end
    local ok = call(core.input.use_item, id) == true
    if ok then M.item_last = { id = id, t = t } end
    return ok
end

--- 2.311.0: NO LINE-OF-SIGHT RAYS ON A CAST. izi unit / position casts run
--- two line-of-sight traces by default (izi_sdk.lua unit_cast_opts
--- check_los: "Omitted or true: both traces run"); check_los = false runs
--- neither. The game still refuses a cast it considers out of sight, and
--- that refusal is what movement/range.lua reads. Returns a copy of opts.
function M.no_los(opts)
    local o = {}
    if type(opts) == "table" then for k, v in pairs(opts) do o[k] = v end end
    o.check_los = false
    return o
end

function M.cast_safe(sp, target, msg, opts)
    if not gate_unit(sp, target, opts) then return false, REFUSED end
    local ok, meta = M.core_cast(sp, target, opts)       -- 2.312.0: core API, not izi
    if ok == true then M.cast_done(sp, target) end
    return ok, meta
end

function M.cast(sp, target, msg, opts)
    if not gate_unit(sp, target, opts) then return false, REFUSED end
    local ok, meta = M.core_cast(sp, target, opts)       -- 2.312.0: core API, not izi
    if ok == true then M.cast_done(sp, target) end
    return ok, meta
end

function M.cast_position(sp, pos, msg, opts)
    local me = local_player()
    if me and pos then
        local o = type(opts) == "table" and opts or {}
        if not M.can_cast_at(sp, me, nil, pos, { skip_range = o.skip_range == true, skip_los = o.check_los == false }) then
            return false, REFUSED
        end
    end
    local ok, meta = M.core_cast_position(sp, pos, opts) -- 2.312.0: core API, not izi
    if ok == true then M.cast_done(sp, nil) end
    return ok, meta
end

return M
