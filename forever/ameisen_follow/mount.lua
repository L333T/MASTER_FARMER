-- ============================================================================
-- Auto BG - mount.lua
-- Mount up for a long walk (the 1-60 product's mount_step, Core API).
-- ============================================================================
-- Used before a walk of more than the Battleground tab's "Mount over (yd)"
-- (60 by default) to an ally or the battlemaster, out of combat, outdoors,
-- with no enemy close. Which mount, looked up every 10 s:
--   1. a class mount spell (Summon Charger / Warhorse, Dreadsteed / Felsteed)
--   2. a mount item in the bags (TBC mounts are items): item info class 15 /
--      subclass 5, swift (min level 60+) first, usable at the player's level
--   3. the game's mount list (core.spell_book.get_mount_info -> core.input.mount)
-- A druid takes Travel Form instead. The walk is stopped and the player stands
-- for the cast (HOLD s); a cast that brings no mount within VERIFY s is a
-- failed try, 3 tries -> no mounting for 20 s.
-- ============================================================================

local follow = require("follow")
local spells = require("spells")
local spellcheck = require("spellcheck")
local ilog = require("ialog")

local M = {}

-- 2.12.2 (log 2026-10-21 21:06: item 260438 used twice 3 s apart, again and again,
-- then "brought no mount 3 times"): a TBC mount cast is 3.0 s, so a 3.0 s VERIFY
-- counted a mount that landed a moment later as failed and pressed it again. Now
-- 4.5 s, and a mount still being cast is never a failed try.
local HOLD, VERIFY, CACHE_S = 3.5, 4.5, 10.0
local CLASS_SPELLS = {
    [2] = { "Summon Charger", "Summon Warhorse" },
    [9] = { "Summon Dreadsteed", "Summon Felsteed" },
}
local CLASS_DRUID = 11
-- 2.13.4 (user: "Instead of using Mount when player class == Shaman use Ghost Wolf, spell
-- id 2645"): a Shaman travels in Ghost Wolf - cast like a mount (stand for the cast, held
-- until the form is up, 3 failed tries -> 20 s off), outdoors only (2.13.5: the client
-- answers "Can only use outside" - the same indoor checks and back-off as a mount);
-- left with core.input.cancel_shapeshift_form (input.md: "druid forms, Ghost Wolf") on
-- M.dismount. A Shaman without Ghost Wolf learned keeps the mount search.
local CLASS_SHAMAN, GHOST_WOLF = 7, 2645

local st = { pending = nil, hold = 0, tries = 0, off_until = 0, found = nil, found_t = -1e9, shift_t = -1e9 }
-- 2.0.3: a mount that brought no mount 3 times is skipped for the session
-- (logs: "item 260759" tried 3 times at every battle start)
local bad = {}
-- 2.0.4 INDOORS (user: "Mount failed because mount attempt was while in a
-- building" - the Warsong Gulch start room): no mount attempt while
-- is_indoors() is true or is_outdoors() is false, and a "can't mount here /
-- only outdoors" game error (M.on_error) backs off INDOOR_S without counting
-- against the mount (it was the place, not the mount).
local INDOOR_S = 10
local indoor_until = 0
local MOUNT_ERRORS = { "can't mount", "cannot mount", "mount here", "outdoors", "outside", "indoors",
    "while swimming" }
-- 2.1.0 (21:24 log): "You can't use that here." for item 260759 at every try in
-- Warsong Gulch - the ITEM is refused there (not the place): skipped, the next
-- mount source is tried. "Can't do that while moving": retried 0.5 s later.
local ITEM_REFUSED = { "can't use that here", "cannot use that here" }
local MOVING = { "while moving" }
M.stats = { casts = 0 }

local m = follow.m

local function now()
    local ok, t = pcall(core.time)
    return (ok and type(t) == "number") and t or 0
end

local function bag_mount(level)
    local ok, ih = pcall(require, "common/utility/inventory_helper")
    if not ok or type(ih) ~= "table" or type(ih.get_character_bag_slots) ~= "function" then return nil end
    local okb, slots = pcall(function() return ih:get_character_bag_slots() end)
    if not okb or type(slots) ~= "table" then return nil end
    local best, best_lvl = nil, -1
    for i = 1, #slots do
        local s = slots[i]
        local id = s and s.item and m(s.item, "get_item_id")
        if type(id) == "number" and id > 0 then
            local okn, info = pcall(core.quests.get_item_info, id)
            if okn and type(info) == "table" and info.class_id == 15 and info.subclass_id == 5 and not bad["item" .. id] then
                local need = tonumber(info.min_level) or 0
                if need <= level and need > best_lvl then best, best_lvl = id, need end
            end
        end
    end
    return best
end

local function journal_mount()
    local okc, n = pcall(core.spell_book.get_mount_count)
    if not okc or type(n) ~= "number" or n <= 0 then return nil end
    for i = 1, n do
        local ok, info = pcall(core.spell_book.get_mount_info, i)
        if ok and type(info) == "table" and info.is_usable == true then return i end
    end
    return nil
end

-- ----------------------------------------------------------------------------
-- 3.25.0 MOUNT LIST (user 2026-12-14: "scan and return a mount list ... a checkbox beside each
-- mount allowing the player to enable only 1 of the mounts known to use when player should use
-- mount. every player class should use this logic including Shaman"). Core API only:
-- core.spell_book.get_mount_count() / get_mount_info(i) -> mount_info { mount_name, spell_id,
-- mount_id, is_active, is_usable, mount_type } (core.lua 5851-5870) and core.input.mount(i).
-- Scanned on the UPDATE tick (M.list_tick), drawn from the cached rows (window.lua Navigation tab).
-- Each mount has a saved box "auto_bg_mount_<mount_id>" (core.menu.checkbox, created once per
-- mount); ticking one unticks every other one. A ticked mount is used by EVERY class - before the
-- class mount spells, a druid's Travel Form and a Shaman's Ghost Wolf. Nothing ticked, or the
-- ticked mount not usable now: the old order (class spell / Ghost Wolf / Travel Form / bag item /
-- first usable mount) is kept, so the bot still rides.
-- ----------------------------------------------------------------------------
-- 3.26.0: the preferred mounts (PREFERRED MOUNTS below), defined before the list scan reads them
M.PREFERRED = {
    { id = 1309405, name = "Veteran Adventurer's Loyal Companion" },
    { id = 1298450, name = "White Kodo" },
}
local PREFERRED_ID = {}
for _, p in ipairs(M.PREFERRED) do PREFERRED_ID[p.id] = p end
M.PREFERRED_ID = PREFERRED_ID
local LIST_GAP = 10.0
local list = { rows = {}, by_id = {}, t = -1e9, want = true, chosen_note = nil }
M.MOUNT_BOX_PREFIX = "auto_bg_mount_"

local function box_on(row)
    if not row or not row.box then return false end
    local ok, on = pcall(function() return row.box:get_state() end)
    return ok and on == true
end

--- Scan the game's mount list now. Rows keep their box across scans; a mount once seen usable
--- stays listed for the session (is_usable may change with the place). Returns the rows.
function M.scan_list()
    local okc, n = pcall(core.spell_book.get_mount_count)
    if not okc or type(n) ~= "number" then n = 0 end
    local seen = {}
    for i = 1, n do
        local ok, info = pcall(core.spell_book.get_mount_info, i)
        if ok and type(info) == "table" and type(info.mount_id) == "number" then
            local id = info.mount_id
            local row = list.by_id[id]
            local pref = PREFERRED_ID[tonumber(info.spell_id) or -1] or PREFERRED_ID[id]     -- 3.26.0
            if info.is_usable == true or info.is_active == true or row or pref then
                if not row then
                    row = { mount_id = id }
                    local okb, box = pcall(core.menu.checkbox, false, M.MOUNT_BOX_PREFIX .. tostring(id))
                    row.box = okb and box or nil
                    list.by_id[id] = row
                end
                row.index = i
                row.name = type(info.mount_name) == "string" and info.mount_name ~= "" and info.mount_name
                    or ("Mount " .. tostring(id))
                row.spell_id = info.spell_id
                row.mount_type = info.mount_type
                row.usable = info.is_usable == true
                row.active = info.is_active == true
                seen[id] = true
            end
        end
    end
    local rows = {}
    for id, row in pairs(list.by_id) do
        if not seen[id] then row.index, row.usable, row.active = nil, false, false end
        rows[#rows + 1] = row
    end
    table.sort(rows, function(a, b)
        if a.name ~= b.name then return tostring(a.name) < tostring(b.name) end
        return a.mount_id < b.mount_id
    end)
    -- only one box may stay ticked (a saved file from before, or two ticked in the Core menu)
    local first
    for i = 1, #rows do
        if box_on(rows[i]) then
            if first then pcall(function() rows[i].box:set(false) end) else first = rows[i] end
        end
    end
    list.rows = rows
    return rows
end

--- Update tick: rescan every LIST_GAP s or when asked (M.request_list).
function M.list_tick(t)
    t = t or now()
    if list.want or t - list.t >= LIST_GAP then
        list.want, list.t = false, t
        M.scan_list()
    end
end

function M.request_list() list.want = true end

--- The cached rows for the window (no game call).
function M.mount_rows() return list.rows end

--- Tick `mount_id` and untick every other mount; a second click on the ticked one unticks it.
--- Returns the new state of that mount's box.
function M.choose(mount_id)
    mount_id = tonumber(mount_id)
    local row = mount_id and list.by_id[mount_id]
    if not row or not row.box then return nil end
    local on = not box_on(row)
    for id, other in pairs(list.by_id) do
        if id ~= mount_id and other.box and box_on(other) then pcall(function() other.box:set(false) end) end
    end
    pcall(function() row.box:set(on) end)
    st.found, st.found_t = nil, -1e9
    ilog.info("mount: %s %s", tostring(row.name), on and "chosen - every class rides it" or "no longer chosen")
    return on
end

--- The ticked mount row, or nil.
function M.chosen_row()
    for _, row in pairs(list.by_id) do
        if box_on(row) then return row end
    end
    return nil
end

--- The ticked mount as a mount entry { kind = "journal", value = index } when usable now, else nil.
local function chosen_mount()
    local row = M.chosen_row()
    if not row then list.chosen_note = nil return nil end
    if row.index and row.usable then
        list.chosen_note = nil
        return { kind = "journal", value = row.index, label = row.name, chosen = true }
    end
    if list.chosen_note ~= row.mount_id then
        list.chosen_note = row.mount_id
        ilog.info("mount: chosen %s is not usable now - the usual mount is used", tostring(row.name))
    end
    return nil
end
M._chosen_mount = chosen_mount

-- ----------------------------------------------------------------------------
-- 3.26.0 PREFERRED MOUNTS (user 2026-12-15: "Ensure these mounts are useable: Veteran Adventurer's
-- Loyal Companion: 1309405, White Kodo: 1298450"). Each id is matched in the game's mount list
-- against mount_info.spell_id OR mount_info.mount_id (core.lua 5854-5860) and cast there with
-- core.input.mount(index) when is_usable; else, when core.spell_book.is_spell_learned(id), cast as
-- a spell. Order: a ticked mount (3.25.0), then these (in this order), then Ghost Wolf / Travel
-- Form / class mount spells / bag item / first usable mount. Always listed on the Navigation tab
-- once the game's mount list has them, usable now or not.
-- ----------------------------------------------------------------------------

--- The first preferred mount usable now: { kind = "journal" | "spell", value, label } or nil.
--- The game's list is read at most every PREF_CACHE_S (M.step runs every update while mounting).
local PREF_CACHE_S = 2.0
local pref = { t = -1e9, v = nil }
local function preferred_mount()
    local t = now()
    if t - pref.t < PREF_CACHE_S then return pref.v end
    pref.t, pref.v = t, nil
    local okc, n = pcall(core.spell_book.get_mount_count)
    local found = {}
    if okc and type(n) == "number" then
        for i = 1, n do
            local ok, info = pcall(core.spell_book.get_mount_info, i)
            if ok and type(info) == "table" and info.is_usable == true then
                local p = PREFERRED_ID[tonumber(info.spell_id) or -1] or PREFERRED_ID[tonumber(info.mount_id) or -1]
                if p and not found[p.id] then found[p.id] = i end
            end
        end
    end
    for _, p in ipairs(M.PREFERRED) do
        if found[p.id] then
            pref.v = { kind = "journal", value = found[p.id], label = p.name, preferred = true }
            return pref.v
        end
        if not bad["spell" .. p.id] then
            local okl, learned = pcall(core.spell_book.is_spell_learned, p.id)
            if okl and learned == true then
                pref.v = { kind = "spell", value = p.id, label = p.name, preferred = true }
                return pref.v
            end
        end
    end
    return nil
end
M._preferred_mount = preferred_mount

--- The mount to use: { kind = "spell" | "item" | "journal", value } or nil.
function M.find(me, t)
    t = t or now()
    local pick = chosen_mount() or preferred_mount()          -- 3.26.0: the preferred mounts next
    if pick then return pick end
    if t - st.found_t < CACHE_S then return st.found end
    st.found_t, st.found = t, nil
    for _, name in ipairs(CLASS_SPELLS[m(me, "get_class")] or {}) do
        local id = spells.find_name(name)
        if id and not bad["spell" .. id] then st.found = { kind = "spell", value = id, label = name } return st.found end
    end
    local item = bag_mount(m(me, "get_level") or 0)
    if item then st.found = { kind = "item", value = item, label = "item " .. item } return st.found end
    local j = journal_mount()
    if j then st.found = { kind = "journal", value = j, label = "mount " .. j } end
    return st.found
end

--- 2.13.4: the Shaman in Ghost Wolf form?
local function in_wolf(me)
    for _, b in ipairs(m(me, "get_buffs") or {}) do
        if type(b) == "table" and (b.buff_id == GHOST_WOLF or b.buff_name == "Ghost Wolf") then return true end
    end
    return false
end
M.in_wolf = in_wolf

-- Travel forms (2.14.0; both calls are declared in the live core.lua: cancel_buff on every client
-- since 2026-10-06, cancel_shapeshift_form since 2026-10-04 as the fallback): the travel
-- forms no spell can be cast in. Left with core.input.cancel_buff on the aura table
-- get_buffs() handed back THIS tick (the API: never a synthesized or older table).
local TRAVEL_FORMS = { ["Ghost Wolf"] = true, ["Travel Form"] = true, ["Aquatic Form"] = true }
local TRAVEL_IDS = { [GHOST_WOLF] = true, [783] = true, [1066] = true }

--- The travel-form aura on `me` this tick (Ghost Wolf / Travel Form / Aquatic Form), or nil.
local function travel_aura(me)
    for _, b in ipairs(m(me, "get_buffs") or {}) do
        if type(b) == "table" and (TRAVEL_IDS[b.buff_id] or TRAVEL_FORMS[b.buff_name]) then return b end
    end
    return nil
end

--- 2.14.0: in a form that blocks every cast (Ghost Wolf, Travel Form, Aquatic Form)?
function M.in_travel_form(me) return travel_aura(me) ~= nil end

local function wolf_known(me)
    if m(me, "get_class") ~= CLASS_SHAMAN then return false end
    local ok, v = pcall(core.spell_book.is_spell_learned, GHOST_WOLF)
    return ok and v == true
end

local function shifted(me, id)
    local buffs = m(me, "get_buffs")
    if type(buffs) ~= "table" then return false end
    for _, b in ipairs(buffs) do
        if type(b) == "table" and (b.buff_id == id or b.buff_name == "Travel Form") then return true end
    end
    return false
end

--- Mount before a long walk. True while it holds the walk (stand for the cast).
--- 3.16.0: `axiom_held` = AXIOM stopped the walk itself at its get-on point (mount_here):
--- nothing of ours is stopped, the cast goes out where the player stands.
function M.step(me, t, axiom_held)
    t = t or now()
    if not me or m(me, "is_mounted") == true or in_wolf(me) then      -- 2.13.4: Ghost Wolf counts as mounted
        st.pending, st.tries = nil, 0
        return false
    end
    local wolf = wolf_known(me)
    if st.pending then
        local casting = m(me, "is_casting_spell") == true or m(me, "is_channelling_spell") == true
        if t - st.pending < VERIFY or casting then return true end
        st.pending = nil
        st.tries = st.tries + 1
        if st.tries >= 3 then
            st.tries, st.off_until = 0, t + 20
            local tried = st.tried or st.found                 -- 3.26.0: the mount really cast
            if tried and tried.kind ~= "journal" and tried.kind ~= "wolf" then
                bad[tried.kind .. tostring(tried.value)] = true
                ilog.info("mount: %s brought no mount 3 times - skipped from now on", tostring(tried.label))
            end
            st.found, st.found_t, st.tried, pref.t = nil, -1e9, nil, -1e9
            ilog.info("mount: 3 tries without a mount - walking for 20 s")
            return false
        end
    end
    if t < st.hold then return true end
    if t < st.off_until then return false end
    if m(me, "is_in_combat") == true or m(me, "is_dead") == true or m(me, "is_ghost") == true then return false end
    -- 2.13.5 (log 2026-10-22 17:21: 4187 Ghost Wolf casts in 10 min, each "Can only use
    -- outside"): Ghost Wolf is outdoor-only on this client like a mount - the indoor checks
    -- and the back-off after a refusal apply to it too (2.13.4 skipped them: a cast every update)
    if m(me, "is_indoors") == true or m(me, "is_outdoors") == false then return false end
    if t < indoor_until then return false end
    if m(me, "is_casting_spell") == true or m(me, "is_channelling_spell") == true then return true end
    -- 3.25.0: a ticked mount comes first for every class (Druid and Shaman included)
    local chosen = chosen_mount() or preferred_mount()       -- 3.26.0: preferred before forms
    if not chosen and m(me, "get_class") == CLASS_DRUID then
        local tf = spells.find_name("Travel Form")
        if tf and not shifted(me, tf) and t - st.shift_t > 2 then
            st.shift_t = t
            if spellcheck.can_cast(tf, me, me, { self = true }) then require("actions").send("mount", tf, core.input.cast_target_spell, tf, me) end
        end
        return false
    end
    local mt = chosen or (wolf and { kind = "wolf", value = GHOST_WOLF, label = "Ghost Wolf" }) or M.find(me, t)
    if not mt then
        st.off_until = t + 60
        return false
    end
    -- 2.2.6: the player must stand for the cast - a running walk is stopped the
    -- safe way (never under 1.5 s old) and the mount waits for it
    local nv, cm = require("bgnav"), package.loaded["combatmove"]
    if not axiom_held and (nv.walking() or (cm and cm.active())) then
        nv.stop()
        if cm then pcall(cm.stop) end
        st.hold = t + 0.5
        return true
    end
    if m(me, "is_moving") == true then
        st.hold = t + 0.5
        return true
    end
    st.pending, st.hold = t, t + HOLD               -- 2.9.0: pending BEFORE the attempt (navsm start hold)
    st.tried = mt                                   -- 3.26.0: banned after 3 failures, whichever source
    local sent, reason
    if mt.kind == "spell" or mt.kind == "wolf" then
        sent, reason = require("actions").send("mount", mt.value, core.input.cast_target_spell, mt.value, me)
    elseif mt.kind == "item" then
        sent, reason = require("actions").send("mount", mt.value, core.input.use_item, mt.value)
    else
        sent, reason = require("actions").send("mount", mt.value, core.input.mount, mt.value)
    end
    -- 2.14.0: cast_target_spell / use_item return false when the client refused - no
    -- pending mount then (nil counts as sent: not every client returns the boolean)
    if reason == "deferred" then
        st.pending, st.hold = nil, t + 0.15
        return true
    end
    if sent == false then
        st.pending, st.hold, st.tries = nil, t + 1.0, (st.tries or 0) + 1
        if st.tries >= 3 then st.tries, st.off_until = 0, t + 20 end
        return false
    end
    M.stats.casts = M.stats.casts + 1
    ilog.info("mount: %s (%s)", tostring(mt.label), mt.kind)
    return true
end

--- 2.9.0: a mount attempt is under way (set just before it, cleared once
--- mounted or when the attempt's VERIFY window ends without a mount).
function M.pending(me)
    if not st.pending then return false end
    if me and (m(me, "is_mounted") == true or in_wolf(me)) then st.pending = nil return false end
    if now() - st.pending >= VERIFY then return false end
    return true
end

--- A UI_ERROR_MESSAGE text: a mount refused for the place -> back off.
function M.on_error(text, t)
    if type(text) ~= "string" or not st.pending then return false end
    local s = text:lower()
    t = t or now()
    for _, k in ipairs(MOVING) do
        if s:find(k, 1, true) then
            st.pending, st.hold, st.tries = nil, t + 0.5, 0
            return true
        end
    end
    for _, k in ipairs(ITEM_REFUSED) do
        if s:find(k, 1, true) then
            if st.found and st.found.kind ~= "journal" then
                bad[st.found.kind .. tostring(st.found.value)] = true
                ilog.info("mount: %s refused here (%s) - skipped, trying the next mount", tostring(st.found.label), text)
            end
            st.pending, st.hold, st.tries, st.found, st.found_t = nil, 0, 0, nil, -1e9
            return true
        end
    end
    for _, k in ipairs(MOUNT_ERRORS) do
        if s:find(k, 1, true) then
            t = t or now()
            indoor_until = t + INDOOR_S
            st.pending, st.hold, st.tries = nil, 0, 0          -- not the mount's fault
            ilog.info("mount refused here (%s) - no mounting for %d s", text, INDOOR_S)
            return true
        end
    end
    return false
end

--- True while the player is still mounted / in a travel form (a leave was asked for).
function M.dismount(me)
    if m(me, "is_mounted") == true then require("actions").send("dismount", "mount", core.input.dismount) return true end
    -- 2.13.4: out of Ghost Wolf (no spell can be cast in the form); 2.14.0: Travel Form
    -- too, through core.input.cancel_buff - the form ends on the next update, and until
    -- then pvp_rot.H.cast still refuses every spell
    local aura = travel_aura(me)
    if not aura then return false end
    if type(core.input.cancel_buff) == "function" then
        require("actions").send("dismount", "form", core.input.cancel_buff, aura)
    else
        require("actions").send("dismount", "form", core.input.cancel_shapeshift_form)       -- fallback: no cancel_buff
    end
    return true
end

-- ============================================================================
-- 3.16.0 MOUNTED TRAVEL THROUGH AXIOM (user 2026-12-13: "Edit the using mount Axiom navigation
-- to use the API"; "Ensure Axiom only uses a mount when outdoors, and dismounts when within 20
-- yards of enemy target"). AXIOM NAV never mounts or dismounts (docs mounted-travel):
--   * a walk that should ride is sent with { mount = true } (axiom.lua S.walk_options) when
--     M.want_ride says so - long (over "Mount over (yd)"), out of combat, a mount known, and not
--     an enemy chase. AXIOM walks on foot to the first outdoor stretch a mount can be ridden
--     (40 yd+; d.why_not_before says why not sooner, e.g. "indoors"), stops, fires mount_here.
--   * mount_here -> M.on_mount_here notes it; M.ride_tick (every update, navsm.tick) casts the
--     mount with M.step(me, t, true) - only OUTDOORS, out of combat, with no enemy player within
--     ENEMY_RIDE_YD and while AXIOM still waits (client:get_mount_here()). Refused: the walk goes
--     on on foot after mount_wait_ms (it never fails for it).
--   * dismount_needed -> M.on_dismount_needed notes it; M.ride_tick dismounts (the walk goes on
--     on foot by itself). pvp.lua dismounts within ENEMY_RIDE_YD of the enemy target.
-- ============================================================================
M.ENEMY_RIDE_YD = 20
M.RIDE_REQ_S = 9                 -- a mount_here older than this is dropped (AXIOM walks on at 8 s)
M.NO_RIDE_WHY = { "combat", "approach", "enemy", "cut off", "flee", "chase", "intercept" }
local over_fn = function() return 60 end
local ride = { here = nil, here_t = -1e9, off = nil, off_t = -1e9 }
M.ride = ride
M.stats.mount_here, M.stats.dismount_needed, M.stats.ride_refused = 0, 0, 0

--- main.lua: the Battleground tab's "Mount over (yd)".
function M.bind_over(fn) if type(fn) == "function" then over_fn = fn end end

local function outdoors(me)
    return m(me, "is_indoors") ~= true and m(me, "is_outdoors") ~= false
end
M.outdoors = outdoors

local function mounted(me)
    return m(me, "is_mounted") == true or in_wolf(me) or travel_aura(me) ~= nil
end

local function enemy_close(me, yd)
    local pv = package.loaded["pvp"]
    if pv and type(pv.enemy_within) == "function" then
        local ok, yes = pcall(pv.enemy_within, me, yd)
        return ok and yes == true
    end
    return false
end

-- 3.26.0 TRIP HINT (Alterac Valley): following a raid member a few yards ahead is a short walk,
-- but the trip (to the AV objective) is long - pvp.lua sets the trip length for HINT_S and
-- want_ride measures the longer of the two against "Mount over (yd)".
M.HINT_S = 2.0
local hint = { yd = 0, t = -1e9 }
M._hint = hint
function M.hint_trip(yd, t)
    hint.yd, hint.t = tonumber(yd) or 0, t or now()
end

--- Should the walk to `goal` (why = navsm's label) be sent with mount = true?
function M.want_ride(me, goal, why, t)
    t = t or now()
    if not me or not goal or mounted(me) then return false end
    local label = tostring(why or ""):lower()
    for _, w in ipairs(M.NO_RIDE_WHY) do if label:find(w, 1, true) then return false end end
    if m(me, "is_in_combat") == true or m(me, "is_dead") == true or m(me, "is_ghost") == true then return false end
    if t < st.off_until then return false end
    local p = m(me, "get_position")
    if not p then return false end
    local d = math.sqrt((goal.x - p.x) ^ 2 + (goal.y - p.y) ^ 2)
    if t - hint.t < M.HINT_S and hint.yd > d then d = hint.yd end          -- 3.26.0: the AV trip
    if d <= (tonumber(over_fn()) or 60) then return false end
    if m(me, "get_class") == CLASS_DRUID then return spells.find_name("Travel Form") ~= nil end
    return wolf_known(me) or M.find(me, t) ~= nil
end

--- AXIOM's mount_here (from axiom.lua's event watch). Acted on in M.ride_tick.
function M.on_mount_here(d)
    ride.here, ride.here_t = type(d) == "table" and d or {}, now()
    M.stats.mount_here = M.stats.mount_here + 1
    ilog.write("ride_here", 2, "AXIOM: mount here (%s yd to ride%s)", tostring(ride.here.ride or "?"),
        ride.here.why_not_before and (", not sooner: " .. tostring(ride.here.why_not_before)) or "")
end

--- AXIOM's dismount_needed (from axiom.lua's event watch). Acted on in M.ride_tick.
function M.on_dismount_needed(d)
    ride.off, ride.off_t = type(d) == "table" and d or {}, now()
    M.stats.dismount_needed = M.stats.dismount_needed + 1
    ilog.write("ride_off", 2, "AXIOM: dismount needed (%s)", tostring(ride.off.why or "?"))
end

--- Every update (navsm.tick). `waiting_on`, `waiting_off`: the client's own get_mount_here /
--- get_dismount_needed answers (a table = waiting, false = not waiting, nil = cannot say).
--- True while a mount cast holds.
function M.ride_tick(me, t, waiting_on, waiting_off)
    t = t or now()
    if not me then return false end
    if waiting_off == false then ride.off = nil end              -- AXIOM is not waiting any more
    if ride.off or waiting_off then
        if mounted(me) then M.dismount(me) else ride.off = nil end
        if t - ride.off_t > 25 then ride.off = nil end
        return false
    end
    if not ride.here and not waiting_on then return false end
    if ride.here and not mounted(me) and not M.pending(me) and waiting_on == false
        and t - ride.here_t > 1 then ride.here = nil return false end  -- AXIOM walked on
    if mounted(me) or t - ride.here_t > M.RIDE_REQ_S and not waiting_on then
        ride.here = nil
        return false
    end
    local why = nil
    if not outdoors(me) then why = "indoors"
    elseif m(me, "is_in_combat") == true then why = "in combat"
    elseif enemy_close(me, M.ENEMY_RIDE_YD) then why = "an enemy within " .. M.ENEMY_RIDE_YD .. " yd" end
    if why then
        M.stats.ride_refused = M.stats.ride_refused + 1
        ilog.write("ride_refused", 5, "AXIOM mount point: not mounting (%s) - walking on on foot", why)
        ride.here = nil
        return false
    end
    return M.step(me, t, true)
end

function M.reset()
    st.pending, st.hold, st.tries, st.off_until, st.found, st.found_t = nil, 0, 0, 0, nil, -1e9
    st.tried, pref.t, pref.v, hint.yd, hint.t = nil, -1e9, nil, 0, -1e9
    ride.here, ride.here_t, ride.off, ride.off_t = nil, -1e9, nil, -1e9
end

return M
