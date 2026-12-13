-- ============================================================================
-- Master Farmer - Polestar Questing
-- mailtake.lua - take a step's collect item out of the mail (Phase 4, I29 / user decision D12)
-- ============================================================================
-- Authors: BLIZZ - Anthonyk
-- Version: see version.lua
-- ============================================================================
-- 0.1.93 / Party 0.2.75. The live Polestar step has an open "get" goal (quest/polestar raw_goals: status active / pending,
-- an item_id) and either the game says there is new mail (core.mail.has_new_mail) or the last inbox read held that item:
--   1. walk to the nearest mailbox - one in sight (a game object named "Mailbox", targeting.visible_objects), else the
--      nearest Codex mailbox of the player's side on this continent (npcdb category "mailbox", MAX_YD at most);
--   2. open it (core.input.use_object, the documented entry for mailboxes) - MAIL_SHOW / MAIL_CLOSED (events.lua) say
--      whether the mail frame is open;
--   3. read the inbox (core.mail.check_inbox, get_num_inbox_items, get_inbox_header_info, get_inbox_item) and take each
--      attachment that is a wanted item (core.mail.take_inbox_item), one every TAKE_GAP s. Cash on delivery mail is never
--      taken. Nothing else is touched: no money, no deletes, no returns.
-- The mail frame closes by itself once the guide walks on. Out of combat and alive only; at most OPEN_MAX opens per visit,
-- and one visit per CHECK_GAP s unless the last read showed a wanted item.
-- ============================================================================

local MT = {
    GAP = 0.5, TAKE_GAP = 0.8, OPEN_GAP = 2.0, OPEN_MAX = 4, NEAR = 4.5, SIGHT_YD = 40, MAX_YD = 400,
    CHECK_GAP = 300, ATTACH_MAX = 12,
}

local st = { open = false, inbox = {}, t = -1e9, take_t = -1e9, open_t = -1e9, opens = 0, visit_t = -1e9, read_t = -1e9,
    said = {}, taken = 0 }
MT._st = st

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function now()
    local okz, izi = pcall(require, "common/izi_sdk")
    local v = okz and type(izi) == "table" and type(izi.now) == "function" and safe(izi.now) or nil
    if type(v) == "number" then return v end
    return safe(function() return core.time() / 1000 end) or 0
end

local function trail(fmt, ...)
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "mail", fmt, ...) end
end

local function once(key, fmt, ...)
    if st.said[key] then return end
    st.said[key] = true
    trail(fmt, ...)
end

function MT.on_mail_show() st.open, st.open_t, st.read_t = true, now(), -1e9 end
function MT.on_mail_closed() st.open = false end
function MT.is_open() return st.open end

--- The items of the live Polestar step's open "get" goals: { [item id] = true }, or nil when none.
function MT.wanted()
    local okp, ps = pcall(require, "quest/polestar")
    if not okp or type(ps) ~= "table" or type(ps.raw_goals) ~= "function" then return nil end
    local out, any = {}, false
    for _, g in ipairs(safe(ps.raw_goals) or {}) do
        local id = tonumber(g.item_id)
        if id and id > 0 and (g.status == "active" or g.status == "pending")
            and type(ps.action_for) == "function" and safe(function() return ps.action_for(g) end) == "get" then
            out[id], any = true, true
        end
    end
    return any and out or nil
end

--- Read the open inbox: st.inbox = { [item id] = { mail index, attachment index } } (cash on delivery mail left out).
function MT.read_inbox()
    st.inbox = {}
    pcall(function() core.mail.check_inbox() end)
    local n = safe(function() return core.mail.get_num_inbox_items() end)
    n = type(n) == "number" and n or 0
    for i = 1, n do
        local h = safe(function() return core.mail.get_inbox_header_info(i) end)
        local cod = type(h) == "table" and tonumber(h.cod_amount) or 0
        local count = type(h) == "table" and tonumber(h.item_count) or 0
        if (cod or 0) <= 0 and (count or 0) > 0 then
            for j = 1, MT.ATTACH_MAX do
                local it = safe(function() return core.mail.get_inbox_item(i, j) end)
                local id = type(it) == "table" and tonumber(it.item_id) or nil
                if id and id > 0 and not st.inbox[id] then st.inbox[id] = { i, j } end
            end
        end
    end
    return n
end

local function pos_of(u)
    local p = safe(function() return u:get_position() end)
    if p and type(p.x) == "number" then return p end
    return nil
end

local function flat(a, b)
    local dx, dy = a.x - b.x, a.y - b.y
    return math.sqrt(dx * dx + dy * dy)
end

--- The nearest mailbox object in sight (a game object named "Mailbox") and its flat distance.
function MT.box_in_sight(here)
    local okt, targeting = pcall(require, "targeting")
    if not okt or type(targeting) ~= "table" or type(targeting.visible_objects) ~= "function" then return nil end
    local best, bd = nil, nil
    for _, o in ipairs(safe(targeting.visible_objects) or {}) do
        if safe(function() return o:is_valid() end) == true and safe(function() return o:is_unit() end) ~= true
            and safe(function() return o:get_name() end) == "Mailbox" then
            local p = pos_of(o)
            local d = p and flat(here, p) or nil
            if d and d <= MT.SIGHT_YD and (not bd or d < bd) then best, bd = o, d end
        end
    end
    return best, bd
end

--- The step needs a wanted item that is (or may be) in the mail.
local function worth_a_visit(want, t)
    for id in pairs(want) do if st.inbox[id] then return true end end
    if t - st.visit_t < MT.CHECK_GAP then return false end
    return safe(function() return core.mail.has_new_mail() end) == true
end

--- One tick. True while the mail run acts (the caller's update ends there).
function MT.tick(player)
    if not player then return false end
    local t = now()
    if t - st.t < MT.GAP then return st.active == true end
    st.t = t
    st.active = false
    if safe(function() return player:is_dead() end) == true or safe(function() return player:is_in_combat() end) == true then
        return false
    end
    local want = MT.wanted()
    if not want then return false end
    if st.open then
        if t - st.read_t >= 2.0 then
            st.read_t = t
            local n = MT.read_inbox()
            once("read:" .. n, "inbox read: %d mail(s)", n)
        end
        for id in pairs(want) do
            local at = st.inbox[id]
            if at then
                if t - st.take_t >= MT.TAKE_GAP then
                    st.take_t = t
                    local ok = pcall(function() core.mail.take_inbox_item(at[1], at[2]) end)
                    st.taken = st.taken + (ok and 1 or 0)
                    trail("taking item %d from mail %d (attachment %d)%s", id, at[1], at[2], ok and "" or " - the call failed")
                    st.inbox[id] = nil
                    st.read_t = -1e9
                end
                st.active = true
                return true
            end
        end
        st.visit_t, st.opens = t, 0
        return false
    end
    if not worth_a_visit(want, t) then return false end
    local here = pos_of(player)
    if not here then return false end
    local box, bd = MT.box_in_sight(here)
    if box then
        if bd > MT.NEAR then
            local bp = pos_of(box)
            pcall(function() require("movement").nav_to({ x = bp.x, y = bp.y, z = bp.z }, false, "npc") end)
            pcall(function() require("state").set_note("Mail", string.format("Mailbox  %.0f yd", bd)) end)
            st.active = true
            return true
        end
        pcall(function() require("movement").nav_stop() end)
        if st.opens >= MT.OPEN_MAX then
            once("gave_up:" .. math.floor(st.visit_t), "the mailbox did not open after %d tries", MT.OPEN_MAX)
            st.visit_t, st.opens = t, 0
            return false
        end
        if t - st.open_t >= MT.OPEN_GAP then
            st.open_t, st.opens = t, st.opens + 1
            pcall(function() core.input.use_object(box) end)
            trail("opening the mailbox (try %d)", st.opens)
        end
        st.active = true
        return true
    end
    local okn, npcdb = pcall(require, "npcdb")
    local e, d = nil, nil
    if okn and type(npcdb) == "table" and type(npcdb.nearest) == "function" then e, d = npcdb.nearest(player, "mailbox") end
    if not e or not d or d > MT.MAX_YD then
        once("none", "mail may hold a step item but no mailbox is known within %d yd", MT.MAX_YD)
        st.visit_t = t
        return false
    end
    once("walk:" .. math.floor(e.x) .. ":" .. math.floor(e.y), "walking to the mailbox at (%.0f, %.0f), %.0f yd, for a step item",
        e.x, e.y, d)
    pcall(function() require("movement").nav_to({ x = e.x, y = e.y, z = e.z }, false, "npc") end)
    pcall(function() require("state").set_note("Mail", string.format("Mailbox  %.0f yd", d)) end)
    st.active = true
    return true
end

function MT.status() return { open = st.open, taken = st.taken, known = st.inbox } end

function MT.reset()
    st.open, st.inbox, st.t, st.take_t, st.open_t, st.opens, st.visit_t, st.read_t = false, {}, -1e9, -1e9, -1e9, 0, -1e9, -1e9
    st.said, st.taken, st.active = {}, 0, false
end

return MT
