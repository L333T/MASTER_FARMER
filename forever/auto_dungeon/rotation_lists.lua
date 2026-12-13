-- ============================================================================
-- Auto Dungeon - rotation_lists.lua: the saved rotation groups - the four
-- legacy flat lists (melee, ranged, healing, totems) plus four geometry-aware
-- DPS sublists (meleesingle, meleemulti, rangedsingle, rangedmulti). Split out
-- of main.lua (DPS rotation prompt, 2026-12-01) so main.lua's Rotation tab
-- drawing stays inside the structure test's 185-local limit. main.lua still
-- owns the tab's drawing; this module owns what a saved list means and holds.
-- ============================================================================
local catalog = require("spell_catalog")
local M = {}

-- All nine saved groups, in the order a per-key save/draft walks them. "buffs" (2026-12-01,
-- moved here from the Supplies tab's single text field) is a flat, always-custom list like
-- totems: no automatic default competes with it, so M.rotation exempts it the same way.
M.groups = { "melee", "ranged", "healing", "totems", "meleesingle", "meleemulti", "rangedsingle", "rangedmulti",
    "buffs" }

-- UI: for each DPS category, which sublist is Single Target / Multi-Target.
M.dps_lists = {
    melee = { single = "meleesingle", multi = "meleemulti" },
    ranged = { single = "rangedsingle", multi = "rangedmulti" },
}

-- An unset sublist derives its order from this flat legacy group (filtered to
-- what the sublist itself accepts) rather than from profiles.defaults, which
-- has no entry for these keys.
local DPS_PARENT = { meleesingle = "melee", meleemulti = "melee", rangedsingle = "ranged", rangedmulti = "ranged" }

local known_ids, racial_ids, selected_spells, totem_slots, selection_ranks, buff_ids
local custom_rotation, rotation_settings

--- d: known_ids, racial_ids, selected_spells, totem_slots, selection_ranks, buff_ids
--- (tables, read fresh - call again after main.lua reassigns them),
--- custom_rotation, rotation_settings.
function M.init(d)
    known_ids, racial_ids, selected_spells, totem_slots, selection_ranks =
        d.known_ids, d.racial_ids, d.selected_spells, d.totem_slots, d.selection_ranks
    custom_rotation, rotation_settings = d.custom_rotation, d.rotation_settings
    buff_ids = d.buff_ids or {}
end

function M.rotation_value(key, group)
    local want = key .. "/" .. group
    for line in (rotation_settings:get_text() or ""):gmatch("[^;]+") do
        local name, value = line:match("^([^=]+)=(.*)$")
        if name == want then return value end
    end
end

function M.write_rotation(key, changes, reset)
    local prefix, rows = key .. "/", {}
    for line in (rotation_settings:get_text() or ""):gmatch("[^;]+") do
        local name = line:match("^([^=]+)=")
        local group = name and name:sub(1, #prefix) == prefix and name:sub(#prefix + 1)
        if not group or (not reset and changes[group] == nil) then rows[#rows + 1] = line end
    end
    for group, value in pairs(changes) do rows[#rows + 1] = prefix .. group .. "=" .. value end
    local value = table.concat(rows, ";")
    if rotation_settings.save then return rotation_settings:save(value) end
    rotation_settings:set_buffer(value)
    return true
end

function M.preferred_mode(key)
    local mode = M.rotation_value(key, "mode")
    if mode then return mode == "preferred" end
    return custom_rotation:get_state()
end

local function is_dps_group(group)
    return group == "melee" or group == "ranged" or DPS_PARENT[group] ~= nil
end

--- Single Target: the same unit-target damage spells (and self-only setup
--- abilities) the flat melee / ranged lists always took. Multi-Target adds a
--- verified footprint requirement (spell_catalog.footprint): a catalog role
--- of "aoe" alone is not evidence of how a spell actually lands.
function M.valid_rotation_spell(group, id)
    if group == "buffs" then return buff_ids[id] ~= nil end
    if not known_ids[id] or racial_ids[id] then return false end
    local row = selected_spells[id]
    if not row then return false end
    if group == "totems" then return row.section == "totems" and totem_slots[id] ~= nil end
    if group == "healing" then return row.section == "healing" end
    if not is_dps_group(group) then return false end
    if row.section ~= "damage" then return false end
    if group == "meleemulti" or group == "rangedmulti" then return catalog.footprint(row) ~= nil end
    return true
end

function M.normalize_rotation(group, value)
    local ids, seen, families = {}, {}, {}
    for text_id in (value or ""):gmatch("%d+") do
        local id = tonumber(text_id)
        id = group == "buffs" and (buff_ids.ranks and buff_ids.ranks[id] or id) or selection_ranks[id] or id
        local buff = group == "buffs" and buff_ids[id]
        local family = type(buff) == "table" and buff.group
        if not seen[id] and (not family or not families[family]) and M.valid_rotation_spell(group, id) then
            ids[#ids + 1], seen[id] = id, true
            if family then families[family] = true end
        end
    end
    return group == "totems" and catalog.totems(ids, totem_slots) or ids
end

--- defaults[group] for the four legacy groups; for a DPS sublist, its parent
--- flat default filtered to what the sublist accepts (no profile has a
--- meleesingle / meleemulti / rangedsingle / rangedmulti entry of its own).
function M.default_list(group, defaults)
    local parent = DPS_PARENT[group]
    if parent then
        local filtered = {}
        -- a profile may define the sublist itself (the Mage's Single Target / Multi-Target spells,
        -- 2026-12-03); every other class derives it from its flat list
        for _, id in ipairs(defaults[group] or defaults[parent] or {}) do
            if M.valid_rotation_spell(group, id) then filtered[#filtered + 1] = id end
        end
        return filtered
    end
    if group == "totems" then return catalog.totems(defaults[group], totem_slots) end
    -- "buffs" has no profile entry (no legacy field to migrate from, unlike
    -- melee/ranged/healing): default to an empty, explicitly-opt-in list rather
    -- than nil, which every caller below treats as "nothing saved yet" (never
    -- confused with an intentionally emptied list - see M.rotation).
    -- a profile's buffs may name two armors (or two blessings): only the first of a group is kept
    if group == "buffs" then return M.normalize_rotation("buffs", table.concat(defaults[group] or {}, ",")) end
    return defaults[group] or {}
end

--- The saved (or, in automatic mode, default) order for `group`. A DPS
--- sublist with nothing saved yet derives from its parent's current order
--- (saved if preferred, else that parent's own default), filtered - so a
--- character with an existing melee/ranged list keeps using those spells
--- under their new Single/Multi-Target split until it is edited and saved.
--- An explicitly saved empty list ("") stays empty; only an absent value
--- (nil) falls back.
function M.rotation(key, group, defaults, legacy, editing)
    if not editing and group ~= "totems" and group ~= "buffs" and not M.preferred_mode(key) then
        return M.default_list(group, defaults)
    end
    local value = M.rotation_value(key, group)
    if value == nil and legacy and M.rotation_value(key, "mode") == nil then
        local old = legacy:get_text()
        if old and old ~= "" then value = old end
    end
    if value == nil then
        local parent = DPS_PARENT[group]
        if parent and defaults[group] == nil then
            local source = M.rotation(key, parent, defaults, legacy, editing)
            local filtered = {}
            for _, id in ipairs(source or {}) do
                if M.valid_rotation_spell(group, id) then filtered[#filtered + 1] = id end
            end
            return filtered
        end
        return M.default_list(group, defaults)
    end
    return M.normalize_rotation(group, value)
end

--- Selecting a DPS sublist for editing switches that spec's draft to "my
--- list", exactly as editing melee / ranged / healing always has.
function M.edit(draft, section, ids)
    draft[section] = table.concat(ids, ",")
    if section == "buffs" then
        draft.buffs_dirty, draft.buff_message = true, nil
    else
        draft.dirty, draft.message = true, nil
        if section ~= "totems" then draft.mode = "preferred" end
    end
end

-- Class/spec keys whose Rotation tab was already opened this session (main.lua picks the first list to
-- show from the role once; Revert recreates the draft but must not reset the list being viewed).
M.viewed = {}

-- Unsaved edits, by class/spec key - kept here (not in main.lua) so switching
-- tabs or sublists preserves them, and Save / Revert can clear them per spec.
local drafts = {}

--- `legacy_for(section, melee)` returns the old native text field a section
--- migrates from (dps_rotation for melee/ranged, healing_rotation for
--- healing, nil otherwise) - main.lua supplies it so this module never has
--- to hold those elements itself.
function M.draft(key, defaults, melee, legacy_for)
    if drafts[key] then return drafts[key] end
    local draft = { mode = M.preferred_mode(key) and "preferred" or "auto", melee = melee }
    for _, section in ipairs(M.groups) do
        local legacy = legacy_for and legacy_for(section, melee)
        draft[section] = table.concat(M.rotation(key, section, defaults, legacy, true) or {}, ",")
    end
    drafts[key] = draft
    return draft
end

function M.add(draft, section, order, id)
    local function group_for(spell_id)
        if section == "totems" then return totem_slots[spell_id] end
        if section == "buffs" then
            local buff = buff_ids[spell_id]
            return type(buff) == "table" and buff.group or nil
        end
    end
    local copy, replaced, group = {}, false, group_for(id)
    for _, current in ipairs(order) do
        if current == id then return end
        if group and group_for(current) == group then
            if not replaced then copy[#copy + 1], replaced = id, true end
        else
            copy[#copy + 1] = current
        end
    end
    if not replaced then copy[#copy + 1] = id end
    M.edit(draft, section, copy)
end

function M.save_buffs(key, draft)
    local value = table.concat(M.normalize_rotation("buffs", draft.buffs), ",")
    if M.write_rotation(key, { buffs = value }) then
        draft.buffs, draft.buffs_dirty, draft.buff_message = value, false, "Buffs set."
    else
        draft.buff_message = "Save failed. Your previous buffs are still active."
    end
end

function M.save_order(key, draft)
    local changes = { mode = draft.mode }
    for _, section in ipairs(M.groups) do
        if section ~= "buffs" then changes[section] = table.concat(M.normalize_rotation(section, draft[section]), ",") end
    end
    if M.write_rotation(key, changes) then
        for field, value in pairs(changes) do draft[field] = value end
        draft.dirty, draft.message = false, "Rotation saved."
    else
        draft.message = "Save failed - the previous rotation is kept."   -- 0.48.0: fits the 960 window
    end
end

function M.revert(key, draft, buffs, defaults, legacy_for)
    if buffs then
        draft.buffs = table.concat(M.rotation(key, "buffs", defaults, nil, true), ",")
        draft.buffs_dirty, draft.buff_message = nil, nil
    else
        M.clear_draft(key)
        local committed = M.draft(key, defaults, draft.melee, legacy_for)
        committed.buffs, committed.buffs_dirty, committed.buff_message = draft.buffs, draft.buffs_dirty, draft.buff_message
    end
end

function M.clear_draft(key) drafts[key] = nil end

return M
