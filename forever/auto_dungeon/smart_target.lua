-- Smart target selection (0.22.0): the Target Selector module ranks the enemies, Auto Dungeon
-- decides which of them it may attack.
--
-- API (live stub common/modules/target_selector.lua, common/utility/ts_override_helper.lua):
--   * ts:create_session(name) is the SESSION override: it sits on top of the user's own Target
--     Selector settings, expires 500 ms after we stop refreshing it and never rewrites them.
--     The permanent setters (ts:set_weight ...) are NOT used: they would change the user's
--     settings for good. Only one session is active at a time (another plugin may hold it).
--   * target_selector:get_targets(limit) returns up to 3 best targets (colon call).
--
-- Never pulls: pull is set to DONT_PULL, and a ranked target is only accepted when it is in the
-- candidate list the caller built from the tank's fight (and what hits us), so an unpulled
-- pack the selector likes is never attacked. No candidate ranked -> the caller's own rule.
local M = {}
M.SESSION_NAME = "BLIZZ Auto Dungeon"
M.RANGE, M.SPLASH_YD, M.LIMIT = 40, 8, 3
-- weight enum key, value. THREAT: less threat of ours = more weight (never pull from the tank);
-- TEAM_TARGET_FOLLOWUP: the party's most-targeted enemy; HEALTH_DECREASE: lower % first (the
-- 0.10.4 rule: finish the weakest); CLOSE: nearer first.
M.WEIGHTS = { { "THREAT", 2 }, { "TEAM_TARGET_FOLLOWUP", 4 }, { "HEALTH_DECREASE", 3 }, { "CLOSE", 1 } }
M.SPLASH_CASTER, M.SPLASH_MELEE = 3, 1

--- host: load() -> ts_override_helper, target_selector (or nil, error); guid(unit); log(message).
function M.new(host)
    local self = { ts = nil, selector = nil, session = nil, failed = false }

    local function report(message)
        if host.log then host.log(message) end
    end

    local function ready()
        if self.session then return true end
        if self.failed then return false end
        local ok, ts, selector = pcall(host.load)
        if not ok or type(ts) ~= "table" or type(selector) ~= "table" or type(ts.create_session) ~= "function"
            or type(selector.get_targets) ~= "function" then
            self.failed = true
            report("Smart target selection unavailable (Target Selector module not found); using the built-in rule.")
            return false
        end
        local made, session = pcall(ts.create_session, ts, M.SESSION_NAME)
        if not made or type(session) ~= "table" then
            self.failed = true
            report("Smart target selection unavailable (no Target Selector session); using the built-in rule.")
            return false
        end
        self.ts, self.selector, self.session = ts, selector, session
        return true
    end

    --- Refresh the session (every update tick while fighting; each call renews its 500 ms TTL).
    function self.tick(caster)
        if not ready() then return false end
        local e, s = self.ts.enums, self.session
        local ok, err = pcall(function()
            s:set_mode(e.mode.SILENT_AUTO)
            s:set_damage_enabled(true)
            s:set_max_range_damage(M.RANGE)
            s:set_pull_mode(e.pull_mode.DONT_PULL)
            s:set_pull_allowed(false)
            for _, row in ipairs(M.WEIGHTS) do
                local name = e.weight[row[1]]
                if name then s:set_weight(e.context.DAMAGE, name, true, row[2]) end
            end
            s:set_weight_multiple_hits(e.context.DAMAGE, true, caster and M.SPLASH_CASTER or M.SPLASH_MELEE, M.SPLASH_YD)
        end)
        if not ok then
            self.failed = true
            self.session = nil
            report("Smart target selection stopped: " .. tostring(err))
            return false
        end
        return true
    end

    --- The best-ranked of `candidates` (a list of units the caller may attack), or nil.
    function self.pick(candidates)
        if not self.session or not self.selector or #(candidates or {}) == 0 then return nil end
        local ok, ranked = pcall(function() return self.selector:get_targets(M.LIMIT) end)
        if not ok or type(ranked) ~= "table" then return nil end
        for _, target in ipairs(ranked) do
            local guid = host.guid(target)
            if guid then
                for _, candidate in ipairs(candidates) do
                    if host.guid(candidate) == guid then return candidate end
                end
            end
        end
    end

    --- Hand the Target Selector back to the user's own settings at once.
    function self.release()
        local session = self.session
        self.session = nil
        if session and type(session.destroy) == "function" then pcall(session.destroy, session) end
    end

    return self
end

return M
