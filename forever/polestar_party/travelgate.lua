-- ============================================================================
-- Master Farmer - Polestar Questing / Polestar Party (shared, byte-identical)
-- travelgate: one hook that holds a LONG HOP (a Mage city teleport, the Hearthstone / Astral Recall, a flight path) for a
-- moment. Polestar Questing never sets it: every hop goes as before. Polestar Party sets it so a LEADER gathers its party before
-- it vanishes (log 2026-12-11 21:57: the leader cast Teleport: Ironforge 12 s after "Leader waits: follower far" and flew on to
-- Refuge Pointe; the follower was left 3527 yd behind and spent 8 minutes walking after it).
--
--   travelgate.set(fn)            fn(kind, name) -> reason string while the hop must wait, nil to let it go; nil clears it
--   travelgate.blocked(kind, name) -> the reason, or nil (no hook / the hook said go / the hook threw)
--   kind: "teleport" | "hearth" | "flight"
-- ============================================================================
local M = { fn = nil }

function M.set(fn)
    M.fn = type(fn) == "function" and fn or nil
end

function M.blocked(kind, name)
    if not M.fn then return nil end
    local ok, why = pcall(M.fn, kind, name)
    if ok and type(why) == "string" and why ~= "" then return why end
    if not ok then
        local el = package.loaded["errorlog"]
        if type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "travel", "travel gate failed: %s", tostring(why)) end
    end
    return nil
end

return M
