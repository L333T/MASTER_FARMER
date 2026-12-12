-- ============================================================================
-- Master Farmer - Polestar Party
-- party/bagjoin.lua - lie down at a party member's Cozy Sleeping Bag
-- ============================================================================
-- 0.2.52 (user 2026-12-11): "If any party member places a Cozy Sleeping Bag, then move player to the Cozy Sleeping Bag Position
-- and use the /lay, until the player has 3 stacks of the Well-Rested UnitAuraID: 429959".
--
-- THE BAG   a game object named "Cozy Sleeping Bag" (core.object_manager.get_all_objects, game_object:get_name) within
--           MEMBER_YD of another party member (party.member_units) - a bag of a stranger elsewhere is left alone.
-- THE WALK  out of combat and alive: movement.approach_to(bag position) until within AT_YD (AXIOM, through the product's
--           movement adapter); party.stop_follow first, so the follow walk does not pull the other way.
-- THE LAY   standing at the bag: movement.nav_stop, then core.input.do_emote("LAYDOWN") (the /lay emote), sent again every
--           LAY_GAP s while the stacks do not grow (a step or a bump stands the player up).
-- THE END   player:get_aura_stacks(429959) >= STACKS (izi game_object extension), the bag gone, combat, death, MAX_S s at one
--           bag (that bag is then left alone), or Party Mode off. A finished or given-up bag is not joined again.
-- tick() returns true while it walks or lies (main.lua ends the update there: no quest step, follow or loot moves the player).
-- ============================================================================

local B = {}

B.BAG_NAME = "Cozy Sleeping Bag"
B.AURA_ID = 429959          -- Well-Rested
B.STACKS = 3
B.MEMBER_YD = 10            -- a bag this close to another party member is theirs
B.SCAN_YD = 100             -- bags farther than this from me are not walked to
B.AT_YD = 2.5               -- standing at the bag
B.LAY_GAP = 20              -- s between two /lay emotes while the stacks do not grow
B.MAX_S = 360               -- s at one bag before it is left
B.SCAN_GAP = 1.0            -- s between two object scans

local st = { bag = nil, t0 = 0, lay_t = -1e9, stacks = 0, done = {}, scan_t = -1e9, said = nil }

local function safe(fn, ...)
    local ok, v = pcall(fn, ...)
    if ok then return v end
    return nil
end

local function ucall(o, m, ...)
    if o == nil then return nil end
    local okf, f = pcall(function() return o[m] end)
    if not okf or type(f) ~= "function" then return nil end
    local ok, v = pcall(f, o, ...)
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
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "party", fmt, ...) end
end

local function note(text)
    local s = mod("state")
    if type(s) == "table" and type(s.set_note) == "function" then pcall(s.set_note, "Party", text) end
end

local function flat(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    return math.sqrt(dx * dx + dy * dy)
end

local function pos(o)
    local p = ucall(o, "get_position")
    if type(p) == "table" or type(p) == "userdata" then
        local x, y, z = safe(function() return p.x end), safe(function() return p.y end), safe(function() return p.z end)
        if type(x) == "number" and type(y) == "number" then return { x = x, y = y, z = tonumber(z) or 0 } end
    end
    return nil
end

local function now()
    local izi = mod("common/izi_sdk")
    if type(izi) == "table" and type(izi.now) == "function" then
        local v = safe(izi.now)
        if type(v) == "number" then return v end
    end
    return core and core.time and (safe(core.time) or 0) or 0
end

--- The default world (the real game); tests replace it.
B.deps = {
    objects = function() return core.object_manager.get_all_objects() end,
    members = function()
        local party = mod("party")
        if type(party) == "table" and type(party.member_units) == "function" then return party.member_units() end
        return {}
    end,
    party_on = function()
        local s = mod("settings")
        return s ~= nil and type(s.party_mode) == "function" and s.party_mode() == 1
    end,
    walk = function(p)
        local mv = mod("movement")
        return mv ~= nil and type(mv.approach_to) == "function" and mv.approach_to(p, false, "party") == true
    end,
    stop = function()
        local mv = mod("movement")
        if mv and type(mv.nav_stop) == "function" then pcall(mv.nav_stop) end
    end,
    stop_follow = function()
        local party = mod("party")
        if type(party) == "table" and type(party.stop_follow) == "function" then pcall(party.stop_follow) end
    end,
    lay = function() return core.input.do_emote("LAYDOWN") end,
}

--- Well-Rested stacks on the player (izi get_aura_stacks; 0 when absent or unreadable).
function B.stacks(player)
    return tonumber(ucall(player, "get_aura_stacks", B.AURA_ID)) or 0
end

--- The nearest Cozy Sleeping Bag within MEMBER_YD of another party member and SCAN_YD of me: { guid, x, y, z, d } or nil.
function B.find(player, me)
    local list = safe(B.deps.objects)
    if type(list) ~= "table" then return nil end
    local others = {}
    for _, u in ipairs(safe(B.deps.members) or {}) do
        local p = pos(u)
        if p then others[#others + 1] = p end
    end
    if #others == 0 then return nil end
    local best
    for _, o in ipairs(list) do
        if ucall(o, "get_name") == B.BAG_NAME then
            local p = pos(o)
            if p then
                local d = flat(me, p)
                local guid = tostring(ucall(o, "get_guid") or (string.format("%.0f:%.0f", p.x, p.y)))
                if d <= B.SCAN_YD and not st.done[guid] and (best == nil or d < best.d) then
                    for _, m in ipairs(others) do
                        if flat(m, p) <= B.MEMBER_YD then
                            best = { guid = guid, x = p.x, y = p.y, z = p.z, d = d }
                            break
                        end
                    end
                end
            end
        end
    end
    return best
end

local function finish(why, keep)
    if st.bag then
        trail("sleeping bag: %s", why)
        if not keep then st.done[st.bag.guid] = true end
    end
    st.bag, st.said = nil, nil
end

--- One update. True while it walks to the bag or lies at it.
function B.tick(player)
    if not player or not B.deps.party_on() then finish("Party Mode off", true) return false end
    if ucall(player, "is_dead_or_ghost") == true then finish("dead", true) return false end
    if ucall(player, "is_in_combat") == true then finish("combat - tried again after the fight", true) return false end
    local t = now()
    local me = pos(player)
    if not me then return false end
    local stacks = B.stacks(player)
    if stacks >= B.STACKS then
        if st.bag then finish(string.format("%d Well-Rested stacks - done", stacks)) end
        return false
    end
    -- the bag: kept while it is still there (looked up every SCAN_GAP s)
    if t - st.scan_t >= B.SCAN_GAP then
        st.scan_t = t
        local found = B.find(player, me)
        if st.bag and (found == nil or found.guid ~= st.bag.guid) then
            -- the bag we lie at went away (picked up / expired) - or a nearer one; take what is there now
            finish(found and "a nearer bag" or "the bag is gone", true)
        end
        if found and st.bag == nil then
            st.bag, st.t0, st.lay_t, st.stacks = found, t, -1e9, stacks
            trail("sleeping bag: a party member's Cozy Sleeping Bag %.0f yd away - going to lie down at it (Well-Rested %d / %d)",
                found.d, stacks, B.STACKS)
            safe(B.deps.stop_follow)
        end
    end
    local bag = st.bag
    if not bag then return false end
    if t - st.t0 > B.MAX_S then
        finish(string.format("%d s at the bag, Well-Rested %d / %d - left", B.MAX_S, stacks, B.STACKS))
        return false
    end
    local d = flat(me, bag)
    if d > B.AT_YD then
        safe(B.deps.walk, { x = bag.x, y = bag.y, z = bag.z })
        st.lay_t = -1e9                                  -- walking stands the player up: lie down again on arrival
        note(string.format("Party: to the Cozy Sleeping Bag (%.0f yd)", d))
        return true
    end
    if ucall(player, "is_moving") == true then safe(B.deps.stop) end
    if stacks > st.stacks then st.stacks, st.lay_t = stacks, t end   -- growing: still lying
    if t - st.lay_t >= B.LAY_GAP then
        st.lay_t = t
        local ok = safe(B.deps.lay)
        trail("sleeping bag: /lay %s (Well-Rested %d / %d)", ok == true and "done" or "not accepted", stacks, B.STACKS)
    end
    note(string.format("Party: lying at the Cozy Sleeping Bag - Well-Rested %d / %d", stacks, B.STACKS))
    return true
end

function B.active() return st.bag ~= nil end

function B.reset()
    st.bag, st.t0, st.lay_t, st.stacks, st.scan_t, st.said = nil, 0, -1e9, 0, -1e9, nil
    st.done = {}
end

B._st = st
return B
