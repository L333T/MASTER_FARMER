-- Crowd-control cross-check (audit 2026-12-05, item 6). The product's own aura list
-- (decisions.controlled + profiles.breakable_control) stays the first rule; this adds the
-- Sylvanas pvp_helper's CC database as a second opinion, so a Polymorph, Sap, Blind or other
-- damage-breakable control the list does not name is not broken by our target pick or AoE.
--
-- API (live stub common/utility/pvp_helper.lua, colon calls):
--   pvp_helper:is_crowd_controlled(unit, type_flags?, min_remaining_ms?, source_filter?)
--       -> is_cc, cc_flag, remaining, is_immune, is_weak
--   pvp_helper.cc_flags (common/enums.lua cc_flags): INCAPACITATE, DISORIENT, SAP (numbers).
-- Only those three flags are asked, one call each (cc_flags.combine's argument contract is not
-- used): ROOT is NOT asked - the Mage's own Frost Nova must never mark its targets "controlled".
-- The stub notes that Forever answers from the MoP database.
-- Loaded on first use, never from header.lua; a missing module, missing flags or a throwing call
-- turns the check off for the session (reported once) and leaves the product's own rule alone.
local M = {}
M.FLAGS = { "INCAPACITATE", "DISORIENT", "SAP" }
M.CACHE_S = 0.25

local deps = {}
local helper, flags, tried, broken = nil, nil, false, false
local cache, cache_n = {}, 0
M.CACHE_MAX = 256

function M.configure(t)
    for k, v in pairs(t or {}) do deps[k] = v end
end

function M.reset()
    helper, flags, tried, broken, cache, cache_n = nil, nil, false, false, {}, 0
end

local function report(message)
    local fn = deps.report or (type(core) == "table" and core.log_error) or nil
    if fn then pcall(fn, "[auto_dungeon cc_check] " .. message) end
end

local function now()
    local clock = deps.clock or (type(core) == "table" and core.time) or nil
    if not clock then return nil end
    local ok, t = pcall(clock)
    return ok and type(t) == "number" and t or nil
end

local function load()
    if tried then return helper end
    tried = true
    local loader = deps.load or function() return require("common/utility/pvp_helper") end
    local ok, h = pcall(loader)
    if not ok or type(h) ~= "table" or type(h.is_crowd_controlled) ~= "function" then return nil end
    local cf = h.cc_flags
    local list = {}
    if type(cf) == "table" then
        for _, name in ipairs(M.FLAGS) do
            if type(cf[name]) == "number" then list[#list + 1] = cf[name] end
        end
    end
    if #list == 0 then
        report("pvp_helper.cc_flags has none of " .. table.concat(M.FLAGS, ", ") .. "; cross-check off")
        return nil
    end
    helper, flags = h, list
    return helper
end

--- true when pvp_helper reports a damage-breakable crowd control on `unit`. enabled() false,
--- an unloaded helper or no GUID answers false (no opinion).
function M.breakable(unit, guid)
    if broken or (deps.enabled and deps.enabled() ~= true) then return false end
    local h = load()
    if not h or unit == nil then return false end
    -- 0.70.0 (API audit): a stored unit that is gone is no opinion - a throw from the helper on it switched the
    -- cross-check off for the whole session
    local valid = (type(unit) == "table" or type(unit) == "userdata") and unit.is_valid
    if type(valid) ~= "function" then return false end
    local ok_valid, is_valid = pcall(valid, unit)
    if not ok_valid or is_valid ~= true then return false end
    local t = now()
    local hit = guid and cache[guid]
    if hit and t and t - hit.at < M.CACHE_S and t >= hit.at then return hit.yes end
    local yes = false
    for _, flag in ipairs(flags) do
        local ok, is_cc = pcall(h.is_crowd_controlled, h, unit, flag)
        if not ok then
            broken = true
            report("is_crowd_controlled failed: " .. tostring(is_cc) .. "; cross-check off for this session")
            return false
        end
        if is_cc == true then yes = true break end
    end
    if guid and t then
        if not cache[guid] then
            cache_n = cache_n + 1
            if cache_n > M.CACHE_MAX then cache, cache_n = {}, 1 end
        end
        cache[guid] = { at = t, yes = yes }
    end
    return yes
end

return M
