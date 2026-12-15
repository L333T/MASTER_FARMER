-- ============================================================================
-- Master Farmer - Polestar Party
-- assist: the leader's target, and the objective step a follower does by itself (required as "party/assist")
-- ============================================================================
-- Called from Task 12's tick only: it registers no callback and sends no input. It reads game objects (always guarded: a unit can
-- go invalid between two lines) and answers a unit or a request table. Whoever calls it carries the answer out with the product's
-- own engine; there is no second combat engine here.
--
--   Follow-up F: both calls take an optional last argument R = party/constants ranges(L) (L = the follow-distance slider). The
--   leader distances are then R.chase (max(30, L + 20)) and the from-me ranges grow with it; without R they are the constants.
--
--   assist.preferred_target(me, leader, R, focus)    -> game_object | nil   (focus = true: also while a mob attacks me)
--       The leader's CURRENT target (leader.unit:get_target(); the leader's unit exists only while the leader is in object range),
--       when it is a valid, living unit I can attack (me.unit:can_attack) within ASSIST_RANGE (40 yd) of me and within
--       LEADER_RANGE (party/constants COMBAT_LEASH, 30 yd) of the LEADER (follow-up C: a mob farther from the leader is not
--       chased; it was only bounded by LEASH_FAR = 40 yd from me before), and is not me. It NEVER overrides a mob that is already attacking me: while targeting.attackers(me.unit) > 0 (or
--       cannot be asked) the answer is nil, and the product's own selection keeps its choice. The caller hands a non-nil answer to
--       targeting.set_preferred(unit) and clears it with targeting.set_preferred(nil).
--       PP 0.3.1: only a target assist.may_engage allows (in combat on me / the leader, a Polestar target, or - Grind while
--       Questing ticked - not grey for me); a mob the leader has only selected is not pulled.
--
--   assist.attacker_of(me, member, R)    -> game_object | nil   (0.2.39) the nearest enemy in combat whose target is that member
--       or its pet (targeting.area_units), attackable by me, in the same ranges as preferred_target, not polymorphed
--
--   assist.do_step(holding, me, leader, R)    -> Request | nil
--       One objective target of a DO quest that this follower may do for itself. Targets come from
--       party/quests.objective_targets(holding) (the shim ids of the quest's unfinished objectives) resolved to LOADED game
--       objects, nearest to ME first, only those within DO_RANGE (30 yd = COMBAT_LEASH, party/constants; 60 yd before
--       follow-up C) of the LEADER:
--         kill      a living npc of objective npc_ids, found by targeting.find_mobs (the engine's own filters: level band, tap,
--                   unreachable, line of sight, death zones; clamped by that finder to its own scan limit of 50 yd from me)
--         loot      a corpse of an objective npc id that the game says holds loot (can_be_looted true, has_loot not false),
--                   found by targeting.find_corpses
--         interact  a world object whose name is the shim name of an objective object id (the product matches world objects by
--                   NAME; no documented call returns an object's entry id - see quest/guide.lua find_object), a basic object,
--                   not a unit or an item, that the client says can be used
--       nil when: the holding is not a table, is ASSIST, is complete or is a no_log entry; the leader or my own unit is not in
--       object range / is invalid / dead; the quest has no objective npc or object ids; nothing qualifies.
--       "Leader idle" means the leader cannot act as an anchor (no valid, living unit in object range). Whether a quest is worth
--       doing at all is party/plan's decision ("do" only when targets_near is true); this only picks the one thing to do.
--
--   Request = { kind = "kill",     unit   = game_object, quest_id, npc_id,    distance }
--           | { kind = "loot",     unit   = game_object, quest_id, npc_id,    distance }
--           | { kind = "interact", object = game_object, quest_id, object_id, distance }
--       distance = yards from me. No point request is produced (an objective spawn that is not loaded as an object is not a request:
--       the follower stays with the leader, who is inside DO_RANGE of it anyway).
--   How the caller carries a request out with the product's existing code (nothing is re-implemented here):
--       kill      targeting.set_current(unit, "kill") then the quest engine's fight (quest/engine fight_unit / engage)
--       loot      loot.note_kill(unit): the product's loot module walks to the corpse and loots it
--       interact  movement.interact(object): walks into reach, then use_object (a world object is never interact_with_object'd)
-- ============================================================================

local C = require("party/constants")

local assist = {}

assist.DO_RANGE = C.DO_RANGE            -- yards from the LEADER inside which an objective target is worth doing
assist.ASSIST_RANGE = 40                -- yards from ME inside which the leader's target is taken (the old LEASH_FAR value)
assist.LEADER_RANGE = C.COMBAT_LEASH    -- yards from the LEADER inside which the leader's target is taken
assist.SCAN_RANGE = C.DO_RANGE + C.LEASH_FAR   -- yards from ME the finders look: a near follower (inside LEASH_FAR) sees every
                                               -- target within DO_RANGE of the leader (targeting clamps it to its own limit)

--- The ranges for this call: R (party/constants ranges(L)) or the constants above.
local function limits(R)
    if type(R) == "table" and type(R.chase) == "number" and type(R.far) == "number" and type(R.leash) == "number" then
        return { leader = R.chase, from_me = math.max(assist.ASSIST_RANGE, R.chase + R.leash), scan = R.chase + R.far }
    end
    return { leader = assist.LEADER_RANGE, from_me = assist.ASSIST_RANGE, scan = assist.SCAN_RANGE, do_range = assist.DO_RANGE }
end

local reported = {}

--- Report an error once per place (AGENTS.md section 4: not every frame).
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local msg = "[Polestar Party] assist " .. where .. ": " .. tostring(err)
    local errorlog = package.loaded["errorlog"]
    if type(errorlog) == "table" and type(errorlog.error) == "function" then
        local ok = pcall(errorlog.error, "assist." .. where, tostring(err))
        if ok then return end
    end
    if type(core) == "table" and type(core.log_error) == "function" then pcall(core.log_error, msg) end
end

local function indexable(v)
    local t = type(v)
    return t == "table" or t == "userdata"
end

--- A call on a game object, guarded: the value or nil. A unit that went invalid throws here; that is reported once per method.
-- PP 0.2.99 (speed): no closure per call - the method is read with pcall(index_of) and called with pcall(f, unit, ...);
-- the same value, and the same report when the read or the call fails
local function index_of(t, k) return t[k] end
local function call(unit, method, ...)
    if not indexable(unit) then return nil end
    local ok, value = pcall(index_of, unit, method)
    if ok then ok, value = pcall(value, unit, ...) end
    if ok then return value end
    report("unit." .. method, value)
    return nil
end

local function valid(unit)
    return indexable(unit) and call(unit, "is_valid") == true
end

local function alive(unit)
    return valid(unit) and call(unit, "is_dead_or_ghost") ~= true and call(unit, "is_dead") ~= true
end

local function guid_of(unit)
    local g = call(unit, "get_guid")
    if type(g) == "string" and g ~= "" then return g end
    return nil
end

--- A module of the product, nil when it cannot be loaded (reported once).
local function module(name)
    local ok, mod = pcall(require, name)
    if ok and type(mod) == "table" then return mod end
    report("require " .. name, mod)
    return nil
end

--- 0.2.87: a unit this client marked unreachable (state.mark_unreachable: no way closer, no spot that sees it - the crab 26 yd
--- under the water in the 2026-12-14 20:23 log) is not handed to the engine again while the mark lasts.
local function unreachable(u)
    local st = package.loaded["state"]
    local g = guid_of(u)
    if type(st) ~= "table" or type(st.is_unreachable) ~= "function" or g == nil then return false end
    local ok, v = pcall(st.is_unreachable, g)
    return ok and v == true
end
assist._unreachable = unreachable

-- ---- PP 0.3.1: which of the leader's / a member's targets I may take -------------------------------------------------------
-- (user 2026-12-15: "Edit logic of the follower attacking enemy targets when UI 'Grind while questing' is disabled. When enabled
-- Follower or Leader should only attack enemy targets the player will get XP from, ignoring Grey targets unless they are a
-- Polestar Addon target"; logs 10:20:11-10:21:19: the level 39 follower took the level 34 leader's merely SELECTED Great Goretusk
-- / Goretusks - grey to both - as "the leader's target", pulled them, and the leader joined to protect it.)
-- A target someone else picked is taken only when:
--   1. "defend": it is in combat on me, on that member or on one of our pets (never leave a party member alone with a mob), or
--   2. "polestar": Polestar wants it - it wears Polestar's skull (quest/pstarget marks with raid icon 8, seen by the whole party)
--      or the live step's kill / collect goals name it (quest/guide.targets: npc ids, exact names), or
--   3. "xp": Grind while Questing is ticked and it is not grey for me (assist.grey_level).
-- Otherwise ("grind off" / "grey") it is left alone: a mob only the leader has selected is not pulled.
assist.SKULL = 8

--- The highest mob level that is grey (no experience) for a character of `level` - the Classic / TBC rule.
function assist.grey_level(level)
    level = tonumber(level)
    if not level or level <= 5 then return 0 end
    if level <= 39 then return level - math.floor(level / 10) - 5 end
    if level <= 59 then return level - math.floor(level / 5) - 1 end
    return level - 9
end

local function grind_on()
    local tg = package.loaded["targeting"]
    if type(tg) ~= "table" or type(tg.grind_questing) ~= "function" then return false end
    local ok, on = pcall(tg.grind_questing)
    return ok and on == true
end

--- Polestar wants this unit: its skull, or the live step's kill / collect goal ids / names.
function assist.polestar_target(u)
    if call(u, "get_target_marker_index") == assist.SKULL then return true end
    local g = package.loaded["quest/guide"]
    if type(g) ~= "table" or type(g.targets) ~= "function" then return false end
    local ok, ids, names = pcall(g.targets)
    if not ok then report("guide.targets", ids) return false end
    local id = call(u, "get_npc_id")
    if type(ids) == "table" and id ~= nil and ids[id] == true then return true end
    local nm = call(u, "get_name")
    return type(names) == "table" and type(nm) == "string" and names[nm] == true
end

--- Is the unit in combat on one of these units (or their pets)?
local function on_us(u, units)
    if call(u, "is_in_combat") ~= true then return false end
    local tg = guid_of(call(u, "get_target"))
    if tg == nil then return false end
    for _, x in ipairs(units) do
        if valid(x) then
            if guid_of(x) == tg then return true end
            local okf, has_pet = pcall(function() return type(x.get_pet) == "function" end)
            local pet = okf and has_pet and call(x, "get_pet") or nil
            if valid(pet) and guid_of(pet) == tg then return true end
        end
    end
    return false
end

--- May I (unit `mine`) attack `target` that `other` (the leader or a member) picked? true/false, reason (see above).
function assist.may_engage(mine, target, other)
    if on_us(target, { mine, other }) then return true, "defend" end
    if assist.polestar_target(target) then return true, "polestar" end
    if not grind_on() then return false, "grind off" end
    local lvl, my = tonumber(call(target, "get_level")), tonumber(call(mine, "get_level"))
    -- an unknown level (or -1, a skull-level mob) is never grey
    if lvl == nil or my == nil or lvl <= 0 or lvl > assist.grey_level(my) then return true, "xp" end
    return false, "grey"
end

--- One trail line per refused unit and reason (the log shows why the follower did not join).
local refused_said = nil
local function said_refusal(u, why)
    local key = tostring(guid_of(u)) .. why
    if refused_said == key then return end
    refused_said = key
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then
        pcall(el.trail, "party", "party target: %s left alone - %s (lvl %s)", tostring(call(u, "get_name")), why,
            tostring(call(u, "get_level")))
    end
end
assist._said_refusal = said_refusal

-- ---- the leader's target ---------------------------------------------------------------------------------------------------
function assist.preferred_target(me, leader, R, focus)
    local lim = limits(R)
    if type(me) ~= "table" or type(leader) ~= "table" then return nil end
    local mine, theirs = me.unit, leader.unit
    if not valid(mine) or not valid(theirs) then return nil end

    -- A mob that is already attacking me is the existing selection's business. Unknown counts as attacked: never guess.
    -- focus = true (2026-12-05, user: "Party members should attack the same target"): the party's focus target is taken even
    -- while a mob attacks me, so every member fights the one target.
    if focus ~= true then
        local targeting = module("targeting")
        if not targeting or type(targeting.attackers) ~= "function" then return nil end
        local okn, n = pcall(targeting.attackers, mine)
        if not okn then report("attackers", n) return nil end
        if type(n) ~= "number" or n > 0 then return nil end
    end

    local target = call(theirs, "get_target")
    if not alive(target) then return nil end
    local guid, my_guid = guid_of(target), guid_of(mine)
    if guid == nil or my_guid == nil or guid == my_guid then return nil end
    if call(mine, "can_attack", target) ~= true then return nil end
    if unreachable(target) then return nil end
    -- a polymorphed target is left alone while others fight (rotations/mage party Polymorph): not the party's focus
    local tgm = package.loaded["targeting"]
    if type(tgm) == "table" and type(tgm.is_polymorphed) == "function" then
        local okp, sheep = pcall(tgm.is_polymorphed, target)
        if okp and sheep == true then return nil end
    end
    -- PP 0.3.1: a mob the leader only selected is not pulled - see assist.may_engage
    local may, why = assist.may_engage(mine, target, theirs)
    if not may then said_refusal(target, why) return nil end
    local d = call(mine, "distance_to", target)
    if type(d) ~= "number" or d > lim.from_me then return nil end
    local dl = call(theirs, "distance_to", target)
    if type(dl) ~= "number" or dl > lim.leader then return nil end
    return target
end

-- ---- an enemy attacking a member -------------------------------------------------------------------------------------------
--- 0.2.39 (user: "If either party member is in combat then all party members attack the enemy target or targets attacking the
--- party member"): the nearest (to the member) living enemy that is in combat and whose target is `member` or its pet, from the
--- product's 360-degree scan (targeting.area_units), that I can attack, within lim.from_me of me and lim.leader of the member,
--- and not polymorphed. nil when the member or my unit is not in object range, or none qualifies. preferred_target covers the
--- member's OWN target; this covers a mob hitting a member that targets something else or nothing.
function assist.attacker_of(me, member, R)
    local lim = limits(R)
    if type(me) ~= "table" or type(member) ~= "table" then return nil end
    local mine, theirs = me.unit, member.unit
    if not valid(mine) or not valid(theirs) then return nil end
    local their_guid, my_guid = guid_of(theirs), guid_of(mine)
    if their_guid == nil or my_guid == nil or their_guid == my_guid then return nil end
    local okf, has_pet = pcall(function() return type(theirs.get_pet) == "function" end)
    local pet = okf and has_pet and call(theirs, "get_pet") or nil
    local pet_guid = valid(pet) and guid_of(pet) or nil
    local targeting = module("targeting")
    if not targeting or type(targeting.area_units) ~= "function" then return nil end
    local ok, list = pcall(targeting.area_units, mine, lim.from_me)
    if not ok then report("area_units", list) return nil end
    local sheep = type(targeting.is_polymorphed) == "function" and targeting.is_polymorphed or nil
    local best, best_d
    for _, u in ipairs(type(list) == "table" and list or {}) do
        if alive(u) and call(u, "is_in_combat") == true then
            local tg = guid_of(call(u, "get_target"))
            if tg ~= nil and (tg == their_guid or (pet_guid ~= nil and tg == pet_guid)) and call(mine, "can_attack", u) == true then
                local poly = false
                if sheep then
                    local okp, v = pcall(sheep, u)
                    poly = okp and v == true
                end
                local d_me = call(mine, "distance_to", u)
                local d_them = call(theirs, "distance_to", u)
                if not poly and not unreachable(u) and type(d_me) == "number" and d_me <= lim.from_me and type(d_them) == "number" and d_them <= lim.leader
                    and (best_d == nil or d_them < best_d) then
                    best, best_d = u, d_them
                end
            end
        end
    end
    return best
end

-- ---- 0.2.56: ONE focus for the whole party ---------------------------------------------------------------------------------
--- 0.2.56 (user 2026-12-11: "ensure party members always Engage with the same targets, if anyone in the party is attacked then
--- all party members attack the enemy target or targets attacking"; log 17:04:04-17:04:50: the leader, in combat after its own
--- kill, walked to loot 5 yd from the follower while 3 enemies killed her).
--- Every living, in-combat enemy I can attack whose target is a party member (me included) or a member's pet, within
--- lim.from_me of me and lim.leader of the member it hits, not polymorphed: the party's attackers. The one all members fight,
--- chosen the same way on every client so they converge on it:
---   1. the leader's current target when it is one of them (the leader leads the fight)
---   2. else the attacker with the lowest health % (it dies first; every client sees the same health)
---   3. a tie: the lower GUID string
--- Returns the unit and the number of attackers, or nil, 0. preferred_target / attacker_of stay for the leader's own pull.
local function health_pct(u)
    local v = tonumber(call(u, "get_health_percentage"))
    if v then return v end
    local h, mx = tonumber(call(u, "get_health")), tonumber(call(u, "get_max_health"))
    if h and mx and mx > 0 then return h / mx * 100 end
    return 100
end

-- 0.2.67 (user 2026-12-11, Health Prediction docs): a follower's health VICTIM_FORECAST_S s ahead - adapt.health_in, its
-- health minus health_prediction:get_incoming_damage - so the leader defends the follower about to take the most damage, not
-- only the one lowest now. The lower of now and the forecast; now alone when the forecast cannot be read.
assist.VICTIM_FORECAST_S = 2.0
local function victim_health(u)
    local now_pct = health_pct(u)
    local ad = package.loaded["adapt"]
    if type(ad) ~= "table" or type(ad.health_in) ~= "function" then return now_pct end
    local ok, f = pcall(ad.health_in, u, assist.VICTIM_FORECAST_S)
    if ok and type(f) == "number" and f == f and f < now_pct then return f end
    return now_pct
end

function assist.party_focus(me, members, lead, R)
    local lim = limits(R)
    if type(me) ~= "table" or type(members) ~= "table" then return nil, 0 end
    local mine = me.unit
    if not valid(mine) then return nil, 0 end
    local victims = {}                      -- guid of a member or its pet -> that member's unit
    for _, m in ipairs(members) do
        if type(m) == "table" and m.online ~= false and valid(m.unit) then
            local g = guid_of(m.unit)
            if g ~= nil then victims[g] = m.unit end
            local okf, has_pet = pcall(function() return type(m.unit.get_pet) == "function" end)
            local pet = okf and has_pet and call(m.unit, "get_pet") or nil
            local pg = valid(pet) and guid_of(pet) or nil
            if pg ~= nil then victims[pg] = m.unit end
        end
    end
    local targeting = module("targeting")
    if not targeting or type(targeting.area_units) ~= "function" then return nil, 0 end
    local ok, list = pcall(targeting.area_units, mine, lim.from_me)
    if not ok then report("party_focus.area_units", list) return nil, 0 end
    local sheep = type(targeting.is_polymorphed) == "function" and targeting.is_polymorphed or nil
    local found, n = {}, 0
    for _, u in ipairs(type(list) == "table" and list or {}) do
        if alive(u) and call(u, "is_in_combat") == true then
            local tg = guid_of(call(u, "get_target"))
            local victim = tg and victims[tg] or nil
            if victim ~= nil and call(mine, "can_attack", u) == true then
                local poly = false
                if sheep then
                    local okp, v = pcall(sheep, u)
                    poly = okp and v == true
                end
                local d_me = call(mine, "distance_to", u)
                local d_v = call(victim, "distance_to", u)
                if not poly and not unreachable(u) and type(d_me) == "number" and d_me <= lim.from_me and type(d_v) == "number" and d_v <= lim.leader then
                    local g = guid_of(u)
                    if g ~= nil and not found[g] then
                        found[g] = u
                        n = n + 1
                    end
                end
            end
        end
    end
    if n == 0 then return nil, 0 end
    if type(lead) == "table" and valid(lead.unit) then
        local lg = guid_of(call(lead.unit, "get_target"))
        if lg ~= nil and found[lg] then return found[lg], n end
    end
    local best, best_hp, best_g
    for g, u in pairs(found) do
        local hp = health_pct(u)
        if best == nil or hp < best_hp - 0.01 or (math.abs(hp - best_hp) <= 0.01 and tostring(g) < tostring(best_g)) then
            best, best_hp, best_g = u, hp, g
        end
    end
    return best, n
end

-- ---- 0.2.64: THE LEADER CHOOSES, THE FOLLOWER FOLLOWS ------------------------------------------------------------------------
-- (user 2026-12-11: "Ensure the party members attack the same target, the Follower should let the Leader choose the enemy
-- targets. If the Follower is attacked then the Leader should attack the target attacking the follower. Use more intelligent
-- party targeting logic")
--
-- assist.leader_choice(me, members, R) -> unit | nil, reason      (the leader's client)
--   The enemies whose target is a FOLLOWER (any member but me) or a follower's pet, in combat, attackable, within lim.from_me
--   of me and lim.leader of the follower, not polymorphed, not claimed by an outside player (targeting.claimed_by_other):
--     1. STICKY: my current target when it is one of them ("keep") - no swap while it lives (no ping-pong on health ticks);
--     2. else the attackers of the follower in the most danger (the lowest health %), and of those the lowest health % mob
--        (it dies first), then the nearest to me, then the lower GUID ("protect").
--   nil when no follower is attacked: the leader's own choice (its cascade / party_focus) stands.
--
-- assist.follower_choice(me, lead, members, R) -> unit | nil, reason    (a follower's client)
--   1. the leader's current target (preferred_target with focus = true: valid, alive, attackable, near me and the leader, not
--      polymorphed) - taken even while a mob hits me: the leader comes to my attacker (leader_choice) and I follow it there;
--   2. else (the leader has no usable target, or is out of object range): the party focus (party_focus) - defend the party.
assist.leader_choice_reason, assist.follower_choice_reason = nil, nil

local function claimed(mine, u)
    local tgm = package.loaded["targeting"]
    if type(tgm) ~= "table" or type(tgm.claimed_by_other) ~= "function" then return false end
    local ok, why = pcall(tgm.claimed_by_other, mine, u)
    return ok and why ~= nil
end

--- Ranking keys { follower health %, mob health %, yards from me, guid }: lower first; numbers within 0.01 are equal.
local function rank_less(a, b)
    for i = 1, 3 do
        if math.abs(a[i] - b[i]) > 0.01 then return a[i] < b[i] end
    end
    return a[4] < b[4]
end

function assist.leader_choice(me, members, R)
    local lim = limits(R)
    if type(me) ~= "table" or type(members) ~= "table" then return nil end
    local mine = me.unit
    if not valid(mine) then return nil end
    local my_guid = guid_of(mine)
    local victims = {}                      -- guid of a follower or its pet -> that follower's unit
    for _, m in ipairs(members) do
        if type(m) == "table" and m ~= me and m.is_self ~= true and m.online ~= false and valid(m.unit) then
            local g = guid_of(m.unit)
            if g ~= nil and g ~= my_guid then
                victims[g] = m.unit
                local okf, has_pet = pcall(function() return type(m.unit.get_pet) == "function" end)
                local pet = okf and has_pet and call(m.unit, "get_pet") or nil
                local pg = valid(pet) and guid_of(pet) or nil
                if pg ~= nil then victims[pg] = m.unit end
            end
        end
    end
    if next(victims) == nil then return nil end
    local targeting = module("targeting")
    if not targeting or type(targeting.area_units) ~= "function" then return nil end
    local ok, list = pcall(targeting.area_units, mine, lim.from_me)
    if not ok then report("leader_choice.area_units", list) return nil end
    local sheep = type(targeting.is_polymorphed) == "function" and targeting.is_polymorphed or nil
    local found, any = {}, false            -- guid -> { u, victim }
    for _, u in ipairs(type(list) == "table" and list or {}) do
        if alive(u) and call(u, "is_in_combat") == true then
            local victim = victims[guid_of(call(u, "get_target")) or ""]
            if victim ~= nil and call(mine, "can_attack", u) == true then
                local poly = false
                if sheep then
                    local okp, v = pcall(sheep, u)
                    poly = okp and v == true
                end
                local d_me, d_v = call(mine, "distance_to", u), call(victim, "distance_to", u)
                local g = guid_of(u)
                if g ~= nil and not poly and type(d_me) == "number" and d_me <= lim.from_me and type(d_v) == "number"
                    and d_v <= lim.leader and not claimed(mine, u) then
                    found[g] = { u = u, victim = victim, d = d_me }
                    any = true
                end
            end
        end
    end
    if not any then return nil end
    local cur = guid_of(call(mine, "get_target"))
    if cur ~= nil and found[cur] then
        assist.leader_choice_reason = "keep"
        return found[cur].u, "keep"
    end
    local best, bk
    for g, f in pairs(found) do
        local k = { victim_health(f.victim), health_pct(f.u), f.d, tostring(g) }
        if best == nil or rank_less(k, bk) then best, bk = f.u, k end
    end
    assist.leader_choice_reason = "protect"
    return best, "protect"
end

function assist.follower_choice(me, lead, members, R)
    local t = assist.preferred_target(me, lead, R, true)
    if t ~= nil then
        assist.follower_choice_reason = "leader"
        return t, "leader"
    end
    local f = assist.party_focus(me, members, lead, R)
    assist.follower_choice_reason = f and "focus" or nil
    return f, f and "focus" or nil
end

-- ---- the objective step ----------------------------------------------------------------------------------------------------
local function id_set(list)
    local set = {}
    for _, id in ipairs(type(list) == "table" and list or {}) do set[id] = true end
    return set
end

--- The lower-cased shim names of the objective object ids: name -> object id.
local function object_names(object_ids)
    local out = {}
    if type(object_ids) ~= "table" or #object_ids == 0 then return out end
    local shim = module("data/shim")
    if not shim or type(shim.object) ~= "function" then return out end
    for _, id in ipairs(object_ids) do
        local ok, rec = pcall(shim.object, id)
        if not ok then report("shim.object", rec) end
        if ok and type(rec) == "table" and type(rec.name) == "string" and rec.name ~= "" then
            out[rec.name:lower()] = id
        end
    end
    return out
end

function assist.do_step(holding, me, leader, R)
    local lim = limits(R)
    local do_range = lim.do_range or lim.leader
    if type(holding) ~= "table" or holding.mode ~= "DO" or holding.complete == true or holding.no_log == true then return nil end
    if type(me) ~= "table" or type(leader) ~= "table" then return nil end
    local mine, anchor = me.unit, leader.unit
    if not valid(mine) or not alive(anchor) then return nil end

    local quests = module("party/quests")
    local targeting = module("targeting")
    if not quests or not targeting then return nil end
    local okt, targets = pcall(quests.objective_targets, holding)
    if not okt then report("objective_targets", targets) return nil end
    if type(targets) ~= "table" then return nil end
    local npc_ids = targets.npc_ids or {}
    local object_ids = targets.object_ids or {}
    if #npc_ids == 0 and #object_ids == 0 then return nil end
    local quest_id = holding.quest_id

    local best, best_d
    local function offer(request, unit)
        local d_me = call(mine, "distance_to", unit)
        local d_leader = call(anchor, "distance_to", unit)
        if type(d_me) ~= "number" or type(d_leader) ~= "number" or d_leader > do_range then return end
        if best_d == nil or d_me < best_d then
            request.distance = d_me
            best, best_d = request, d_me
        end
    end

    if #npc_ids > 0 then
        if type(targeting.find_mobs) == "function" then
            local ok, list = pcall(targeting.find_mobs, mine, npc_ids, lim.scan, true)
            if not ok then report("find_mobs", list) end
            for _, u in ipairs(ok and type(list) == "table" and list or {}) do
                if alive(u) then offer({ kind = "kill", unit = u, quest_id = quest_id, npc_id = call(u, "get_npc_id") }, u) end
            end
        end
        if type(targeting.find_corpses) == "function" then
            local wanted = id_set(npc_ids)
            local ok, list = pcall(targeting.find_corpses, mine, lim.scan)
            if not ok then report("find_corpses", list) end
            for _, u in ipairs(ok and type(list) == "table" and list or {}) do
                local npc_id = valid(u) and call(u, "get_npc_id") or nil
                if npc_id ~= nil and wanted[npc_id]
                    and call(u, "can_be_looted") == true and call(u, "has_loot") ~= false then
                    offer({ kind = "loot", unit = u, quest_id = quest_id, npc_id = npc_id }, u)
                end
            end
        end
    end

    if #object_ids > 0 and type(targeting.visible_objects) == "function" then
        local names = object_names(object_ids)
        if next(names) ~= nil then
            local ok, list = pcall(targeting.visible_objects)
            if not ok then report("visible_objects", list) end
            for _, o in ipairs(ok and type(list) == "table" and list or {}) do
                if valid(o) and call(o, "is_basic_object") == true and call(o, "is_unit") ~= true and call(o, "is_item") ~= true then
                    local name = call(o, "get_name")
                    local object_id = type(name) == "string" and names[name:lower()] or nil
                    if object_id ~= nil and call(o, "can_be_used") == true then
                        offer({ kind = "interact", object = o, quest_id = quest_id, object_id = object_id }, o)
                    end
                end
            end
        end
    end
    return best
end

--- Forget the once-per-place error reports (a new session / tests).
function assist.reset()
    reported = {}
    refused_said = nil
end

return assist
