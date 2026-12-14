-- ============================================================================
-- Auto BG - afk.lua
-- Anti-AFK: a short forward nudge while standing around (2.14.0: no clear_afk).
-- ============================================================================
-- 2.3.1 (user: "Create a nudge forward anti afk function", core.input.clear_afk):
--   * core.input.clear_afk() every CLEAR_S while Auto BG runs. The API notes
--     call it deprecated: the client raises the flag again at once and only
--     real input resets the idle clock - so it is the nudge that counts.
--   * the NUDGE: after IDLE_S standing still (no movement seen), a tap of the
--     forward key (move_forward_start, released NUDGE_S later) - real input.
-- Never in combat, while casting / channelling, while a walk of ours runs, or
-- while the battlemaster's window is being used (bg state "talk"). The Anti-AFK
-- box on the Battleground tab turns it off.
-- ============================================================================

local follow = require("follow")
local ilog = require("ialog")

local M = {}

M.CLEAR_S = 30
M.IDLE_S = 60
M.NUDGE_S = 0.15

local st = { clear_t = -1e9, still_t = nil, nudge_until = nil }
M.stats = { clears = 0, nudges = 0 }

local m = follow.m

--- Every update while Auto BG runs. `busy` = a walk of ours runs / an NPC window is in use.
function M.tick(t, me, busy)
    if st.nudge_until then                       -- release the tap on time
        if t >= st.nudge_until then
            pcall(core.input.move_forward_stop)
            st.nudge_until, st.still_t = nil, t
        end
        return
    end
    -- 2.14.0 (review): no core.input.clear_afk - the API marks it DEPRECATED; the
    -- forward nudge below is the real reset
    if not me then return end
    local moving = m(me, "is_moving") == true
    if moving or busy then
        st.still_t = t
        return
    end
    st.still_t = st.still_t or t
    if t - st.still_t < M.IDLE_S then return end
    if m(me, "is_in_combat") == true or m(me, "is_casting_spell") == true or m(me, "is_channelling_spell") == true then
        return
    end
    if pcall(core.input.move_forward_start) then
        st.nudge_until = t + M.NUDGE_S
        M.stats.nudges = M.stats.nudges + 1
        ilog.write("afk_nudge", 30, "anti-AFK: forward nudge after %d s standing still", M.IDLE_S)
    end
end

--- Release a tap in progress (Stop / unload).
function M.reset()
    if st.nudge_until then pcall(core.input.move_forward_stop) end
    st.clear_t, st.still_t, st.nudge_until = -1e9, nil, nil
end

return M
