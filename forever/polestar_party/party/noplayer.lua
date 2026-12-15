-- ============================================================================
-- Master Farmer - Polestar Party
-- party/noplayer.lua - says when the client has had no local player for a while
-- ============================================================================
-- 0.2.95 (audit docs/POLESTAR_PARTY_TWO_CLIENT_AUDIT_2026-12-15.md L3: both clients lost their player at 00:35 - a disconnect
-- or a stuck loading screen - and ticked heartbeats for 4 hours; the session summary put 15,592 s on the last guide status
-- "Go to Boat to Stormwind Harbor" and 15,508 s on "Party: defending"). main.lua calls M.tick every bot tick before it returns
-- for a missing player: after M.AFTER s without one, ONE trail line, and the status reads "No player for N min" (so the summary
-- names the dead time); when the player is back, one line says how long it was gone.
local M = {}
M.AFTER = 300

local S = { since = nil, said = false }

local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "party", fmt, ...) end
end

--- now: the bot clock (s); has_player: a valid local player this tick. Returns the status text while the player has been
--- missing M.AFTER s or more, else nil.
function M.tick(now, has_player)
    if type(now) ~= "number" then return nil end
    if has_player then
        if S.said and S.since then
            trail("no local player for %.0f min - the player is back", (now - S.since) / 60)
        end
        S.since, S.said = nil, false
        return nil
    end
    if not S.since or now < S.since then S.since = now end
    local gone = now - S.since
    if gone < M.AFTER then return nil end
    if not S.said then
        S.said = true
        trail("no local player for %.0f min (a disconnect or a loading screen) - nothing runs until a player is in the world again",
            gone / 60)
    end
    return string.format("No player for %d min (disconnected or loading) - waiting", math.floor(gone / 60))
end

function M.reset() S.since, S.said = nil, false end
M._S = S

return M
