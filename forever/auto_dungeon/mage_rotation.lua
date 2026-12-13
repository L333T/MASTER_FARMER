-- ============================================================================
-- mage_rotation.lua - Auto Dungeon 0.79.0: the Polestar Party Mage rotation
-- ============================================================================
-- User 2026-12-13: "Edit the Mage rotation logic to use the polestar_party rotation, keep the use of lower rank spells
-- (mage_ranks.lua: lower ranks at or below 25 % mana)." Auto Dungeon's combat engine is the frozen Zygor Forever one
-- (build_plugins ZYGOR_ROTATION, never edited - AGENTS.md section 0), so Polestar Party's Mage catalog rules
-- (polestar_party/data/class_spells.lua W.MAGE, ice_lance.lua, wards.lua, rotations/mage.lua cone_chill) are carried
-- here and run AHEAD of the engine in every Mage combat tick (main.lua encounter.mage_priority). Ported rules:
--   Cold Snap        offensive: Cone of Cold down for > 7 s, target within 10 yd, a tough target or 2+ enemies close;
--                    defensive: < 30 % health or 3+ enemies within 10 yd with Frost Nova down and Ice Barrier down;
--                    Ice Block down below 25 % health
--   Fire / Frost Ward only while that school is about to land: an enemy casting it at the Mage, or an elemental of
--                    that element fighting it; >= 20 % mana, the ward not up
--   Ice Lance        shatter (frozen target or Fingers of Frost): 2+ charges with 3+ s left and Frostbolt ready ->
--                    Frostbolt first; 1 charge / a freeze that outlasts a Frostbolt -> Frostbolt, Ice Lance at 80 % of
--                    its cast (M.tail); too little time -> Ice Lance now. Also the finisher: target <= 20 % or fleeing
--   Arcane Missiles  Missile Barrage up (or 3 Arcane Blast stacks); never with Fingers of Frost up or a frozen target
--                    Ice Lance can take; a Fingers of Frost charge during the channel ends it with Ice Lance (M.tail)
--   Cone of Cold     one target: 5 Winter's Chill stacks within 10 yd, or a melee mob that reached the Mage (targets it
--                    within 10 yd); the cone path (mage_cast.cone_hits) still refuses a cone over a sheep / unpulled mob
-- The engine's own copies wait (M.engine_holds): Ice Lance, Arcane Missiles, Cold Snap and the wards are this module's;
-- Fire Blast waits while Ice Lance has a shatter window; Fireball waits until Frostbolt / Frostfire Bolt slowed the
-- target (unless frozen, a caster, or no slowing bolt can be cast now). Frost Nova waits while a Fingers of Frost
-- charge can go into Ice Lance (M.nova_waits; a party is always "grouped" here), unless kiting a melee enemy.
-- Evocation safety (rotations/mage.lua mage.oom_plan): no 8 s channel with 2+ free enemies on the Mage, nor with one free
-- enemy in melee reach (not frozen at 8+ yd) - Frost Nova / the walk-back make the distance first (M.evoc_blocked).
-- Pure decisions over a context `c` (M.context builds it from the game; the tests build their own).
-- ============================================================================
local M = {}

M.FREEZE_IDS = { 12494, 122, 865, 6131, 10230, 1220855, 1310354 }      -- Frostbite, Frost Nova (+ Forever ranks)
M.FOF = { ids = { 400669, 400670, 401741 }, name = "Fingers of Frost" }
M.BARRAGE = { ids = { 400588, 401736, 44401 }, name = "Missile Barrage" }
M.CHILL = { ids = { 12579 }, name = "Winter's Chill" }
M.BLAST = { ids = { 400574 }, name = "Arcane Blast" }
M.SLOW_NAMES = { "Frostbolt", "Frostfire Bolt" }
M.IL_RANGE, M.EXPIRING_S, M.MELEE_YD = 30, 3, 8
M.FROSTBOLT_CAST, M.TAIL_PCT, M.TAIL_MS = 3.0, 0.8, 450
M.CHILL_STACKS, M.CONE_RANGE = 5, 10
M.WARD_MIN_MANA, M.WARD_RANGE, M.WARD_ELEMENTAL_YD, M.WARD_MIN_CAST_MS = 20, 40, 30, 300
M.WARD_WORDS = {
    fire = { "fire", "flame", "fiery", "magma", "lava", "ember", "blaze", "infern", "cinder", "pyre", "scorch" },
    frost = { "water", "frost", "ice", "snow", "tide", "glacial", "chill", "frozen", "rime", "sleet" },
}
M.ELEMENTAL = 4                                                          -- creature type id (enums fallback)

-- Every rank id of each family, lowest first (mage_data ranks, Polestar's Forever ids added). Only learned ones are cast.
M.FAMILIES = {
    ["Frostbolt"] = { 116, 205, 837, 7322, 8406, 8407, 8408, 10179, 10180, 10181, 25304 },
    ["Frostfire Bolt"] = { 401502, 1237312, 1237313 },
    ["Ice Lance"] = { 1312002, 400640, 1240044, 1240045, 1240046, 1240047 },
    ["Arcane Missiles"] = { 5143, 5144, 5145, 8416, 8417, 10211, 10212, 25345 },
    ["Cone of Cold"] = { 120, 8492, 10159, 10160, 10161 },
    ["Frost Nova"] = { 122, 865, 6131, 10230, 1220855, 1310354 },
    ["Ice Barrier"] = { 11426, 13031, 13032, 13033 },
    ["Ice Block"] = { 11958 },
    ["Cold Snap"] = { 12472 },
    ["Fire Ward"] = { 543, 8457, 8458, 10223, 10225, 28610 },
    ["Frost Ward"] = { 6143, 8461, 8462, 10177, 28609 },
}
-- the damage spells the rank picker (mage_ranks) chooses a rank for; the rest go at the highest learned rank
M.RANKED = { ["Ice Lance"] = true, ["Arcane Missiles"] = true, ["Cone of Cold"] = true }
-- cast on the Mage itself
M.SELF = { ["Cold Snap"] = true, ["Fire Ward"] = true, ["Frost Ward"] = true }
-- the engine's copies this module owns
M.OWNED = { ["Ice Lance"] = true, ["Arcane Missiles"] = true, ["Cold Snap"] = true, ["Fire Ward"] = true,
    ["Frost Ward"] = true }

M.enabled = true

local function call(obj, name, ...)
    local f = obj and obj[name]
    if type(f) ~= "function" then return nil end
    local ok, v = pcall(f, obj, ...)
    if ok then return v end
    return nil
end

local function in_list(list, id)
    for i = 1, #list do if list[i] == id then return true end end
    return false
end

--- Rows (get_buffs / get_debuffs) -> stacks and seconds left of the aura `spec` ({ ids, name }); 0 when absent.
function M.aura_rows(rows, spec, now_ms)
    if type(rows) ~= "table" then return 0, nil end
    for _, r in ipairs(rows) do
        if type(r) == "table" and (in_list(spec.ids or {}, r.buff_id) or (spec.name and r.buff_name == spec.name)) then
            local n = tonumber(r.count) or 0
            if n < 1 then n = 1 end
            local left = nil
            if type(r.expire_time) == "number" and r.expire_time > 0 and type(now_ms) == "number" then
                left = math.max(0, (r.expire_time - now_ms) / 1000)
            end
            return n, left
        end
    end
    return 0, nil
end

-- ----------------------------------------------------------------------------------------------------------------------
-- decisions (pure over c)
-- ----------------------------------------------------------------------------------------------------------------------
local function usable(c, n) return c.ticked(n) and c.known(n) end
local function lance_in_use(c) return usable(c, "Ice Lance") end
local function shatter_window(c) return c.frozen() or c.fof() > 0 end
M.shatter_window = shatter_window

--- Ice Lance eligibility (ice_lance.lua IL.eligible): "frozen" / "fof" with stacks and seconds left, else nil.
function M.lance_eligible(c)
    if not lance_in_use(c) or c.busy() or not c.target_ok() then return nil end
    if (tonumber(c.dist()) or 99) > M.IL_RANGE or c.cd_left("Ice Lance") > 0 then return nil end
    if c.frozen() then return "frozen" end
    local stacks, left = c.fof()
    if stacks > 0 then return "fof", stacks, left end
    return nil
end

local function frostbolt_now(c)
    return usable(c, "Frostbolt") and c.cd_left("Frostbolt") == 0 and not c.moving()
end

local function window_lasts(c, why, left)
    local need = M.FROSTBOLT_CAST + 0.5
    if why == "fof" then return left == nil or left >= need end
    local fl = c.freeze_left()
    return type(fl) == "number" and fl >= need
end

--- ice_lance.lua IL.should_cast + the 0.2.82 finisher.
function M.lance_wanted(c)
    local why, stacks, left = M.lance_eligible(c)
    if why then
        if why == "fof" and stacks >= 2 and (left == nil or left >= M.EXPIRING_S) and frostbolt_now(c) then return false end
        if frostbolt_now(c) and window_lasts(c, why, left) then return false end    -- Frostbolt, Ice Lance at its tail
        return true
    end
    if not lance_in_use(c) or c.busy() or not c.target_ok() or not c.in_combat() then return false end
    if (tonumber(c.dist()) or 99) > M.IL_RANGE or c.cd_left("Ice Lance") > 0 then return false end
    return c.thp() <= 20 or c.tfleeing() == true
end

function M.missiles_wanted(c)
    if not usable(c, "Arcane Missiles") or not c.in_combat() or not c.target_ok() then return false end
    if c.fof() > 0 then return false end
    if lance_in_use(c) and c.frozen() then return false end
    return c.buff_stacks(M.BARRAGE) > 0 or c.buff_stacks(M.BLAST) >= 3
end

function M.cone_wanted(c)
    if not usable(c, "Cone of Cold") or not c.in_combat() or not c.target_ok() then return false end
    if c.cd_left("Cone of Cold") > 0 then return false end
    if (tonumber(c.dist()) or 99) > M.CONE_RANGE then return false end
    return c.chill_stacks() >= M.CHILL_STACKS or c.reached() == true
end

function M.cold_snap_wanted(c)
    if not usable(c, "Cold Snap") or not c.in_combat() or c.cd_left("Cold Snap") > 0 then return false end
    local function down(n) return usable(c, n) and c.cd_left(n) > 3 end
    local near = c.near(10)
    if usable(c, "Cone of Cold") and c.cd_left("Cone of Cold") > 7 and (tonumber(c.dist()) or 99) <= 10
        and (c.tough() or near >= 2) then return true end
    if (c.hp() < 30 or near >= 3) and down("Frost Nova")
        and (not usable(c, "Ice Barrier") or c.cd_left("Ice Barrier") > 3) then return true end
    if c.hp() < 25 and down("Ice Block") then return true end
    return false
end

function M.ward_wanted(c, school)
    local name = school == "fire" and "Fire Ward" or "Frost Ward"
    if not usable(c, name) or not c.in_combat() or c.cd_left(name) > 0 then return false end
    if c.mana() < M.WARD_MIN_MANA or c.buff_up(name) then return false end
    return c.ward_threat(school) ~= nil
end

--- The spells to try this tick, in Polestar's order (cooldown, wards, procs, Cone of Cold).
function M.wanted(c)
    local out = {}
    if not M.enabled or not c or not c.mage() then return out end
    if M.cold_snap_wanted(c) then out[#out + 1] = "Cold Snap" end
    if M.ward_wanted(c, "fire") then out[#out + 1] = "Fire Ward" end
    if M.ward_wanted(c, "frost") then out[#out + 1] = "Frost Ward" end
    if M.lance_wanted(c) then out[#out + 1] = "Ice Lance" end
    if M.missiles_wanted(c) then out[#out + 1] = "Arcane Missiles" end
    if M.cone_wanted(c) then out[#out + 1] = "Cone of Cold" end
    return out
end

--- Should the frozen engine skip its own copy of `name` this tick?
function M.engine_holds(c, name)
    if not M.enabled or not c or not c.mage() then return false end
    if M.OWNED[name] then return true end
    if name == "Fire Blast" then return lance_in_use(c) and shatter_window(c) end
    if name == "Fireball" then
        local slow = false
        for _, n in ipairs(M.SLOW_NAMES) do
            if usable(c, n) and c.can_cast(n) then slow = true end
        end
        if not slow then return false end
        return not (c.chilled() or c.frozen() or c.tcaster() == true)
    end
    return false
end

--- Pure (mage.oom_plan's safety part): i = { free (enemies attacking the Mage, not held), near_free (the closest free
--- one's yards or nil) }. Returns true with the reason when Evocation must wait.
M.EVOC_MELEE = 8
function M.evoc_blocked_by(i)
    local free = tonumber(i and i.free) or 0
    if free > 1 then return true, "more than one free attacker" end
    if free == 1 and (tonumber(i.near_free) or 99) < M.EVOC_MELEE then return true, "a free attacker in melee" end
    return false, nil
end
function M.evoc_blocked(c)
    if not M.enabled or not c or not c.mage() then return false, nil end
    local free, near = c.free_attackers()
    return M.evoc_blocked_by({ free = free, near_free = near })
end

--- Frost Nova waits while a Fingers of Frost charge can go into Ice Lance (not while kiting a melee enemy).
function M.nova_waits(c)
    if not M.enabled or not c or not c.mage() then return false end
    if c.moving() and c.near(M.MELEE_YD) >= 1 then return false end
    if c.fof() < 1 then return false end
    return M.lance_eligible(c) ~= nil
end

--- During a cast / channel: Ice Lance over the end of a Frostbolt on a shatter target (80 %+ done, <= 450 ms left), or
--- over an Arcane Missiles channel once Fingers of Frost is up. Returns "tail" / "missiles" when Ice Lance should be
--- sent now (once per cast). s = { cast_id, rem_ms, frostbolt (bool), missiles (bool) }.
M._tail = nil
function M.tail(c, s)
    if not M.enabled or not c or not c.mage() or type(s) ~= "table" then M._tail = nil return nil end
    local id, rem = tonumber(s.cast_id) or 0, tonumber(s.rem_ms) or 0
    if id <= 0 or rem <= 0 then return nil end
    local st = M._tail
    if not st or st.cast_id ~= id or rem > (st.last_rem or 0) + 50 then
        st = { cast_id = id, first_rem = rem, sent = false }
        M._tail = st
    end
    st.last_rem = rem
    if st.sent or not lance_in_use(c) or not c.target_ok() then return nil end
    if (tonumber(c.dist()) or 99) > M.IL_RANGE or c.cd_left("Ice Lance") > 0 then return nil end
    if s.missiles and c.fof() > 0 then
        st.sent = true
        return "missiles"
    end
    if not s.frostbolt then return nil end
    local done = 1 - rem / math.max(st.first_rem, 1)
    if done < M.TAIL_PCT or rem > M.TAIL_MS then return nil end
    if not c.frozen() and c.fof() < 1 then return nil end
    st.sent = true
    return "tail"
end

-- ----------------------------------------------------------------------------------------------------------------------
-- the game context
-- ----------------------------------------------------------------------------------------------------------------------
--- d = { me, target, pack, ticked(name) -> bool, izi, enums (common/enums or nil), now_ms }
function M.context(d)
    local me, target = d.me, d.target
    local memo = {}
    local function once(key, fn)
        local v = memo[key]
        if v == nil then
            v = fn()
            if v == nil then v = false end
            memo[key] = v
        end
        return v
    end
    local function alive(u)
        return u ~= nil and call(u, "is_valid") == true and call(u, "is_dead") ~= true
    end
    local function guid(u) return u and call(u, "get_guid") or nil end
    local function spell_of(id)
        local ok, s = pcall(d.izi.spell, id)
        return ok and s or nil
    end
    local function learned(name)
        return once("learned:" .. name, function()
            local out = {}
            for _, id in ipairs(M.FAMILIES[name] or {}) do
                local s = spell_of(id)
                if s and call(s, "is_learned") == true then out[#out + 1] = id end
            end
            return out
        end)
    end
    local c = {}
    c.learned = learned
    function c.mage() return call(me, "get_class") == 8 end
    function c.ticked(name) return d.ticked == nil or d.ticked(name) == true end
    function c.known(name) local l = learned(name) return type(l) == "table" and #l > 0 end
    function c.cd_left(name)
        local l = learned(name)
        if type(l) ~= "table" or #l == 0 then return 99 end
        local ok, cd = pcall(core.spell_book.get_spell_cooldown, l[#l])
        return ok and tonumber(cd) or 0
    end
    function c.can_cast(name)
        local l = learned(name)
        if type(l) ~= "table" or #l == 0 or not target then return false end
        local s = spell_of(l[#l])
        return s ~= nil and call(s, "is_castable_to_unit", target, { skip_moving = true, skip_facing = true }) == true
    end
    function c.busy() return call(me, "is_casting_spell") == true or call(me, "is_channelling_spell") == true end
    function c.moving() return call(me, "is_moving") == true end
    function c.in_combat() return call(me, "is_in_combat") == true end
    function c.hp() return tonumber(call(me, "get_health_percentage")) or 100 end
    function c.mana()
        local max, cur = tonumber(call(me, "get_max_power", 0)), tonumber(call(me, "get_power", 0))
        if not max or max <= 0 or not cur then return 100 end
        return cur * 100 / max
    end
    function c.target_ok()
        return alive(target) and call(me, "can_attack", target) == true
    end
    function c.thp() return tonumber(call(target, "get_health_percentage")) or 100 end
    function c.dist() return once("dist", function() return tonumber(call(me, "distance_to", target)) or 99 end) end
    function c.tfleeing() return d.fleeing ~= nil and target ~= nil and d.fleeing(target) == true end
    function c.tcaster()                     -- as the engine's c.tcaster: casting now, or a mana pool
        return once("tcaster", function()
            if not target or call(target, "is_casting_spell") == true then return target ~= nil end
            local pt = d.enums and type(d.enums.power_type) == "table" and d.enums.power_type.MANA or 0
            local m = tonumber(call(target, "get_max_power", pt))
            return m ~= nil and m > 0
        end)
    end
    function c.tough()
        if not target then return false end
        return call(target, "is_boss") == true or (tonumber(call(target, "get_classification")) or 0) >= 1
    end
    function c.near(r)
        return once("near:" .. r, function()
            local n = 0
            for _, u in ipairs(d.pack or {}) do
                local dd = alive(u) and tonumber(call(me, "distance_to", u))
                if dd and dd <= r then n = n + 1 end
            end
            return n
        end)
    end
    local function buffs() return once("buffs", function() return call(me, "get_buffs") or {} end) end
    local function tdebuffs() return once("tdebuffs", function() return target and call(target, "get_debuffs") or {} end) end
    function c.buff_stacks(spec) return (M.aura_rows(buffs(), spec, d.now_ms)) end
    function c.buff_up(name) return (M.aura_rows(buffs(), { ids = M.FAMILIES[name] or {}, name = name }, d.now_ms)) > 0 end
    function c.fof() return M.aura_rows(buffs(), M.FOF, d.now_ms) end
    function c.frozen() return (M.aura_rows(tdebuffs(), { ids = M.FREEZE_IDS }, d.now_ms)) > 0 end
    function c.freeze_left()
        local n, left = M.aura_rows(tdebuffs(), { ids = M.FREEZE_IDS }, d.now_ms)
        return n > 0 and left or nil
    end
    function c.chill_stacks() return (M.aura_rows(tdebuffs(), M.CHILL, d.now_ms)) end
    function c.chilled()
        for _, n in ipairs(M.SLOW_NAMES) do
            if M.aura_rows(tdebuffs(), { ids = M.FAMILIES[n] or {}, name = n }, d.now_ms) > 0 then return true end
        end
        return false
    end
    --- enemies of the pack whose target is the Mage and that are not frozen at EVOC_MELEE yd or more; the closest one's yd
    function c.free_attackers()
        local n, near = 0, nil
        for _, u in ipairs(d.pack or {}) do
            local ut = alive(u) and call(u, "get_target")
            if ut and guid(ut) ~= nil and guid(ut) == guid(me) then
                local dd = tonumber(call(me, "distance_to", u)) or 99
                local held = dd >= M.EVOC_MELEE and M.aura_rows(call(u, "get_debuffs") or {}, { ids = M.FREEZE_IDS }, d.now_ms) > 0
                if not held and not (d.controlled and d.controlled(u)) then
                    n = n + 1
                    if not near or dd < near then near = dd end
                end
            end
        end
        return n, near
    end
    function c.reached()
        local t = target and call(target, "get_target")
        return t ~= nil and guid(t) ~= nil and guid(t) == guid(me) and c.dist() <= M.CONE_RANGE
    end
    function c.ward_threat(school)
        local flags = d.enums and d.enums.spell_schools_flags
        for _, u in ipairs(d.pack or {}) do
            if alive(u) then
                local dd = tonumber(call(me, "distance_to", u)) or 99
                local ut = call(u, "get_target")
                local on_me = ut ~= nil and guid(ut) == guid(me)
                if on_me and dd <= M.WARD_RANGE and call(u, "is_casting_spell") == true and type(flags) == "table"
                    and type(flags.contains) == "function" then
                    local id = tonumber(call(u, "get_active_spell_id")) or 0
                    local rem = tonumber(call(u, "get_channeling_or_casting_remaining_ms")) or 0
                    local okS, sch = pcall(core.spell_book.get_spell_school, id)
                    local flag = flags[school == "fire" and "Fire" or "Frost"]
                    if id > 0 and rem >= M.WARD_MIN_CAST_MS and okS and sch and flag then
                        local okc, yes = pcall(flags.contains, sch, flag)
                        if okc and yes == true then return "casting" end
                    end
                end
                if on_me and dd <= M.WARD_ELEMENTAL_YD then
                    local ct = d.enums and type(d.enums.creature_type) == "table" and d.enums.creature_type.ELEMENTAL or M.ELEMENTAL
                    if call(u, "get_creature_type") == ct then
                        local nm = string.lower(tostring(call(u, "get_name") or ""))
                        for _, w in ipairs(M.WARD_WORDS[school] or {}) do
                            if nm:find(w, 1, true) then return "elemental" end
                        end
                    end
                end
            end
        end
        return nil
    end
    return c
end

return M
