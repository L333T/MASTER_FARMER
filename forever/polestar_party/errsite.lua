-- ============================================================================
-- errsite.lua - 0.1.34 (audit API-03)
--
-- The product's local `safe(fn)` helpers used to swallow every error and
-- return nil, so a typo or nil index in product logic looked like "nothing to
-- do" and the bot idled with no log line. They now pass the error here: it is
-- reported once per site (the helper's file plus the error's own "file:line",
-- or its first words when it has none) through errorlog, at most MAX sites per
-- session. The helpers still return nil, so behaviour is unchanged.
-- ============================================================================

local M = {}

M.MAX = 50

local seen, count = {}, 0

local function site_of(where, err)
    local text = tostring(err)
    local at = text:match("([%w_/%.%-]+%.lua:%d+)")
    return tostring(where) .. "|" .. (at or text:sub(1, 80))
end

--- Report err from the helper in `where` once per site. True when it was reported now.
function M.report(where, err)
    local key = site_of(where, err)
    if seen[key] or count >= M.MAX then return false end
    seen[key] = true
    count = count + 1
    local el = package.loaded["errorlog"]
    if type(el) == "table" and type(el.error) == "function" then
        pcall(el.error, "safe " .. tostring(where), err)
    else
        pcall(function()
            core.log_warning("[Master Farmer] " .. tostring(where) .. ": " .. tostring(err)
                .. " (reported once)")
        end)
    end
    return true
end

function M.count() return count end

function M._reset() seen, count = {}, 0 end

return M
