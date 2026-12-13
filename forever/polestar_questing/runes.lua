-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party
-- runes.lua - keep a Mage stocked with Rune of Teleportation (item 17031)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- 0.1.74 / Party 0.2.53 (user 2026-12-11): "If player class is Mage check inventory for Rune of Teleportation itemID: 17031,
-- If the players inventory has =< 1 then if the player has at least 1 Rune of Teleportation then the player should cast
-- Teleport: Ironforge SpellID: 3562 if no Rune of Teleportation exists in players inventory, Then Navigate to the closest
-- reagents vendor from player's position and buy (20) Rune of Teleportation. Then resume the Polestar Questing, using the
-- quickest navigation method to return to questing area."
--
-- RULE   a Mage, out of combat, alive, no vendor trip running, with at most 1 rune in the bags:
--   1 rune + Teleport: Ironforge learned  -> stop the walk and cast Teleport: Ironforge (it uses the last rune), then buy.
--   0 runes (or the teleport could not be cast / is not learned) -> walk to the nearest reagent vendor (npcdb "reagent",
--          the guide's vendor data, this continent), open it and buy until 20 runes are in the bags.
-- RETURN nothing special: once the runes are bought this module lets go and the guide's own far travel (quest/ps_travel:
--        flights, Hearthstone, city teleports - the quickest known way) takes the character back to the questing area.
-- ENDS   combat (the fight is left to the rest of the update; the run carries on after it), not enough gold or no stock
--        (blocked for BLOCK_S), no reagent vendor known (blocked for BLOCK_S), MAX_S seconds without the runes.
-- tick() returns true while it casts, walks or buys (main.lua ends the update there).
-- ============================================================================

local R = {}

R.RUNE = 17031                -- Rune of Teleportation
R.TELEPORT_IF = 3562          -- Teleport: Ironforge
R.LOW = 1                     -- at or below this many runes the run starts
R.BUY_TO = 20                 -- runes bought
R.CHECK_GAP = 5.0             -- s between two looks at the bags while idle
R.BUY_GAP = 0.9               -- s between two buy calls
R.CAST_WAIT = 25.0            -- s after the teleport cast for the landing (10 s cast + loading screen)
R.JUMP_YD = 300               -- a jump this long is the teleport's landing
R.NPC_NEAR = 60               -- yd: the reagent vendor is looked for by id from here
R.MAX_S = 900                 -- s a run may take before it is given up
R.BLOCK_S = 1800              -- s no new run after a run gave up
R.CAST_TRIES = 3
R.MAGE = 8
-- 0.1.89 / Party 0.2.71 (log 2026-12-12 09:43: the run picked Llana in Astranaar 1138 yd away while the guide's Teleport:
-- Stormwind was being cast, then walked at her from Stormwind - 11,866 yd, another continent - for 11 minutes): no run starts
-- during a cast or R.SETTLE_S s after a long jump (teleport, hearth, flight end), and a run picks its vendor again after a jump
-- or when the vendor is R.REPICK_X times farther than when it was picked.
R.SETTLE_S = 10
R.REPICK_X = 3

local st = { phase = nil, t0 = 0, check_t = -1e9, block_until = 0, cast_t = 0, cast_pos = nil, tries = 0,
    vendor = nil, skip = {}, buy_t = -1e9, said = nil }

local function safe(fn, ...)
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function mod(name)
    local loaded = package.loaded[name]
    if loaded ~= nil then return loaded end
    local ok, m = pcall(require, name)
    if ok then return m end
    return nil
end

local function trail(fmt, ...)
    local el = mod("errorlog")
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "runes", fmt, ...) end
end

local function note(text)
    local s = mod("state")
    if type(s) == "table" and type(s.set_note) == "function" then pcall(s.set_note, "Runes", text) end
end

local function now()
    local izi = mod("common/izi_sdk")
    if type(izi) == "table" and type(izi.now) == "function" then
        local v = safe(izi.now)
        if type(v) == "number" then return v end
    end
    return 0
end

local function pos(o)
    local p = safe(function() return o:get_position() end)
    if p == nil then return nil end
    local x, y, z = safe(function() return p.x end), safe(function() return p.y end), safe(function() return p.z end)
    if type(x) ~= "number" or type(y) ~= "number" then return nil end
    return { x = x, y = y, z = tonumber(z) or 0 }
end

local function flat(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    return math.sqrt(dx * dx + dy * dy)
end

--- The default world (the real game); tests replace it.
R.deps = {
    count = function()
        local b = mod("bags")
        return (b and type(b.count) == "function") and (tonumber(safe(b.count, R.RUNE)) or 0) or 0
    end,
    learned = function(id)
        return safe(function() return core.spell_book.has_spell(id) end) == true
            or safe(function() return core.spell_book.is_spell_learned(id) end) == true
    end,
    cast = function(id)
        local izi, sc = mod("common/izi_sdk"), mod("spellcheck")
        if type(izi) ~= "table" or type(sc) ~= "table" or type(sc.cast_safe) ~= "function" then return false, "no cast path" end
        local spell = safe(izi.spell, id)
        if spell == nil then return false, "no spell" end
        local ok, sent, meta = pcall(sc.cast_safe, spell, nil, "Teleport: Ironforge")
        return ok and sent == true, ok and type(meta) == "table" and meta.reason or nil
    end,
    stop = function()
        local mv = mod("movement")
        if mv and type(mv.nav_stop) == "function" then pcall(mv.nav_stop) end
        local party = mod("party")
        if type(party) == "table" and type(party.stop_follow) == "function" then pcall(party.stop_follow) end
    end,
    resting = function()                      -- never walks off in the middle of a meal
        local rs = mod("resting")
        return type(rs) == "table" and ((type(rs.is_resting) == "function" and rs.is_resting() == true)
            or (type(rs.is_consuming) == "function" and rs.is_consuming() == true))
    end,
    vendor_busy = function()
        local v = mod("vendor")
        return type(v) == "table" and type(v.is_busy) == "function" and v.is_busy() == true
    end,
    nearest_vendor = function(player, skip)
        local db = mod("npcdb")
        if type(db) ~= "table" or type(db.nearest) ~= "function" then return nil end
        return db.nearest(player, "reagent", skip)
    end,
    find_npc = function(player, npc_id)
        local t = mod("targeting")
        return t and type(t.find_npc) == "function" and t.find_npc(player, npc_id, R.NPC_NEAR) or nil
    end,
    walk = function(p)
        local mv = mod("movement")
        return mv ~= nil and type(mv.approach_to) == "function" and mv.approach_to(p, false, "interaction") == true
    end,
    interact = function(unit)
        local mv = mod("movement")
        return mv ~= nil and type(mv.interact) == "function" and mv.interact(unit) == true
    end,
    merchant_open = function()
        local v = mod("vendor")
        return type(v) == "table" and type(v.merchant_open) == "function" and v.merchant_open() == true
    end,
    buy = function(player)
        local s = mod("supplies")
        if type(s) ~= "table" or type(s.buy_ids) ~= "function" then return false, "stock" end
        return s.buy_ids({ R.RUNE }, R.BUY_TO, "Rune of Teleportation", player)
    end,
}

local function finish(why, block)
    if st.phase then trail("rune run: %s", why) end
    st.phase, st.vendor, st.said, st.tries = nil, nil, nil, 0
    if block then st.block_until = now() + R.BLOCK_S end
end

local function start_buy(player, t, why)
    local D = R.deps
    local v, d = D.nearest_vendor(player, st.skip)
    if not v then
        finish("no reagent vendor known on this continent - " .. why .. "; tried again in " .. R.BLOCK_S .. " s", true)
        return false
    end
    st.phase, st.vendor, st.vendor_d = "buy", v, d
    trail("rune run: %s - %s (%s) %.0f yd away, buying %d Rune of Teleportation", why, tostring(v.name), tostring(v.npc_id),
        d or -1, R.BUY_TO)
    return true
end

--- One update. True while it casts, walks or buys.
function R.tick(player)
    if not player then return false end
    local t = now()
    if safe(function() return player:get_class() end) ~= R.MAGE then return false end
    if safe(function() return player:is_dead_or_ghost() end) == true then return false end
    if safe(function() return player:is_in_combat() end) == true then return false end   -- the fight first; the run waits
    local D = R.deps
    local here = pos(player)
    local jumped = false
    if here and st.last_pos and t - (st.last_t or -1e9) <= 5 and flat(here, st.last_pos) >= R.JUMP_YD then
        jumped, st.jump_t = true, t
    end
    if here then st.last_pos, st.last_t = here, t end
    if st.phase == nil then
        if t < st.block_until or t - st.check_t < R.CHECK_GAP then return false end
        if t - (st.jump_t or -1e9) < R.SETTLE_S then return false end
        if safe(function() return player:is_casting() end) == true then return false end
        st.check_t = t
        local n = D.count()
        if n > R.LOW or D.vendor_busy() or D.resting() then return false end
        st.t0, st.tries, st.skip = t, 0, {}
        if n >= 1 and D.learned(R.TELEPORT_IF) then
            st.phase = "teleport"
            trail("rune run: %d Rune of Teleportation left - Teleport: Ironforge, then %d more at a reagent vendor", n, R.BUY_TO)
        elseif not start_buy(player, t, n == 0 and "no Rune of Teleportation" or "1 Rune of Teleportation, Teleport: Ironforge not learned") then
            return false
        end
    end
    if t - st.t0 > R.MAX_S then
        finish(string.format("no %d runes after %d s - given up for %d s", R.BUY_TO, R.MAX_S, R.BLOCK_S), true)
        return false
    end
    local me = pos(player)
    if not me then return false end

    if st.phase == "teleport" then
        note("Runes: Teleport: Ironforge")
        if safe(function() return player:is_casting() end) == true then return true end
        if st.cast_pos then
            -- sent: wait for the landing (a long jump), or the cast to come to nothing
            if flat(me, st.cast_pos) >= R.JUMP_YD then
                st.cast_pos = nil
                return start_buy(player, t, "landed in Ironforge")
            end
            if t - st.cast_t < R.CAST_WAIT then return true end
            st.cast_pos = nil
            trail("rune run: Teleport: Ironforge sent but no landing within %.0f s", R.CAST_WAIT)
        end
        if st.tries >= R.CAST_TRIES then
            return start_buy(player, t, "Teleport: Ironforge could not be cast")
        end
        D.stop()
        if safe(function() return player:is_moving() end) == true then return true end
        st.tries = st.tries + 1
        local ok, why = D.cast(R.TELEPORT_IF)
        if ok then
            st.cast_t, st.cast_pos = t, me
            trail("rune run: Teleport: Ironforge cast")
        else
            trail("rune run: Teleport: Ironforge refused (%s), try %d / %d", tostring(why or "no reason"), st.tries, R.CAST_TRIES)
        end
        return true
    end

    -- buy: walk to the reagent vendor, open it, buy until BUY_TO
    if D.count() >= R.BUY_TO then
        finish(string.format("%d Rune of Teleportation in the bags - back to the guide", D.count()))
        return false
    end
    local v = st.vendor
    if not D.merchant_open() then
        local dv = flat(me, v)
        if jumped or (st.vendor_d and dv > R.REPICK_X * math.max(st.vendor_d, 100)) then
            if not start_buy(player, t, string.format("%s moved far (%.0f yd from it) - the nearest reagent vendor again",
                tostring(v.name), dv)) then return false end
            v = st.vendor
        end
    end
    if D.merchant_open() then
        if t - st.buy_t < R.BUY_GAP then return true end
        st.buy_t = t
        local acted, failure = D.buy(player)
        if acted then
            note(string.format("Runes: buying Rune of Teleportation (%d / %d)", D.count(), R.BUY_TO))
            return true
        end
        if failure == "gold" then
            finish("not enough gold for Rune of Teleportation - tried again in " .. R.BLOCK_S .. " s", true)
            return false
        end
        if failure == "stock" or failure == "blind" then
            st.skip[v.npc_id or -1] = true
            trail("rune run: %s does not sell Rune of Teleportation (%s) - the next reagent vendor", tostring(v.name), failure)
            if not start_buy(player, t, "the last vendor had none") then return false end
            return true
        end
        return true
    end
    local unit = v.npc_id and D.find_npc(player, v.npc_id) or nil
    if unit then
        D.interact(unit)                      -- walks the last yards itself, then opens the vendor
        note("Runes: at the reagent vendor " .. tostring(v.name))
        return true
    end
    local d = flat(me, v)
    if d < 8 then
        st.skip[v.npc_id or -1] = true
        trail("rune run: at %s's place but the vendor is not there - the next reagent vendor", tostring(v.name))
        if not start_buy(player, t, "the last vendor was missing") then return false end
        return true
    end
    D.walk({ x = v.x, y = v.y, z = me.z })
    note(string.format("Runes: to the reagent vendor %s (%.0f yd)", tostring(v.name), d))
    return true
end

function R.active() return st.phase ~= nil end

function R.reset()
    st.phase, st.t0, st.check_t, st.block_until, st.cast_t, st.cast_pos, st.tries = nil, 0, -1e9, 0, 0, nil, 0
    st.vendor, st.skip, st.buy_t, st.said = nil, {}, -1e9, nil
    st.vendor_d, st.last_pos, st.last_t, st.jump_t = nil, nil, nil, nil
end

R._st = st
return R
