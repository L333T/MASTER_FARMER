-- What Auto Dungeon is doing right now, for the status window and the GUI's
-- status panel. The update tick writes it; drawing only reads the strings.
local M = { kind = "idle", text = "Stopped", since = 0 }

--- Record the current action. Returns true so a decision can end with
--- `return act(...)` without changing what the caller returns.
function M.set(kind, text, now)
    text = tostring(text or "")
    if M.kind ~= kind or M.text ~= text then
        local changed = M.kind ~= kind
        M.kind, M.text, M.since = kind, text, now or M.since
        -- 0.61.0: told once per change of kind (the session log)
        if changed and type(M.on_change) == "function" then pcall(M.on_change, kind, text) end
    end
    return true
end

function M.reset(text)
    M.kind, M.text, M.since = "idle", text or "Stopped", 0
end

--- "Name (12 yd)" for a unit name and a squared distance; "-" without a name.
function M.who(name, d2)
    if type(name) ~= "string" or name == "" then return "-" end
    if type(d2) ~= "number" then return name end
    return string.format("%s (%d yd)", name, math.floor(math.sqrt(d2) + 0.5))
end

--- A 0..1 fraction as "87%", "-" when unknown.
function M.percent(fraction)
    if type(fraction) ~= "number" or fraction ~= fraction then return "-" end
    return string.format("%d%%", math.floor(math.max(0, math.min(1, fraction)) * 100 + 0.5))
end

--- Seconds as 00:00:00.
function M.clock(seconds)
    seconds = math.max(0, math.floor(seconds or 0))
    return string.format("%02d:%02d:%02d", math.floor(seconds / 3600), math.floor(seconds / 60) % 60, seconds % 60)
end

return M
