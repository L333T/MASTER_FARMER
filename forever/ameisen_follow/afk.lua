-- ============================================================================
-- Auto BG - afk.lua
-- Anti-AFK: core.input.clear_afk() every CLEAR_S while Auto BG runs.
-- ============================================================================
-- 3.19.0 (user 2026-12-13: "Edit the Anti-Afk logic to use the following API:
-- core.input.clear_afk", then, asked whether to keep the forward nudge beside it:
-- "Replace the nudge"). The forward-key nudge (2.3.1 - 3.18.0) is gone; no key is
-- pressed any more.
--
-- core.input.clear_afk() -> nil (live stub core.lua:5380, declared + present in the
-- capture). The stub marks it @deprecated: it clears the AFK FLAG, which the client
-- raises again from its own idle timer, and it does not reset the timer that decides
-- the kick - only real input (a move, a turn, a cast, a click) does. Auto BG's walks,
-- casts and targeting are such input; a long wait with none of them is not covered.
-- The Anti-AFK box on the General tab turns it off.
-- ============================================================================

local ilog = require("ialog")

local M = {}

M.CLEAR_S = 30

local st = { clear_t = -1e9 }
M.stats = { clears = 0 }

--- Every update while Auto BG runs (and is not paused). `me` / `busy` are kept for the
--- caller's signature; clear_afk is not input, so neither gates it.
function M.tick(t, me, busy)
    if type(t) ~= "number" or t - st.clear_t < M.CLEAR_S then return end
    st.clear_t = t
    local fn = core and core.input and core.input.clear_afk
    if type(fn) ~= "function" then
        ilog.write("afk_missing", 600, "anti-AFK: core.input.clear_afk is not available on this core")
        return
    end
    local ok, err = pcall(fn)
    if ok then
        M.stats.clears = M.stats.clears + 1
        ilog.write("afk_clear", 300, "anti-AFK: clear_afk (every %d s)", M.CLEAR_S)
    else
        ilog.write("afk_err", 600, "anti-AFK: clear_afk failed: %s", tostring(err))
    end
end

--- Stop / unload / a walk starting (axiom.lua, bg.lua): no key is held any more, so nothing to
--- release; the 30 s clock is kept (walks start often - a reset there would call it every walk).
function M.reset() end

return M
