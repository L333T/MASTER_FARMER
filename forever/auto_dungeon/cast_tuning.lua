-- Casting tuning that learns from pulled aggro (0.48.0, user: "intelligent logic for fine tuning the casting
-- logic"). The Casting tab's sliders set the area-spell threat limit and the pull delay; this module keeps a
-- per-session correction on top of them:
--   * an area spell is recorded with the enemies the tank held when it was cast (GUID -> unit);
--   * if one of them turns on us within STRIKE_WINDOW_S, the spell took aggro: the effective threat limit
--     drops STEP_PCT (never under FLOOR_PCT) and the delay grows STEP_DELAY (never over CAP_DELAY);
--   * after RELAX_AFTER clean area spells in a row the correction steps back RELAX_PCT / RELAX_DELAY toward
--     the sliders. The sliders themselves are never changed; Reset (or a reload) forgets the correction.
-- Pure: the caller supplies `now`, the unit -> victim GUID reader and our own GUID.
local M = {}
M.STRIKE_WINDOW_S = 3
M.STEP_PCT, M.STEP_DELAY = 10, 0.5
M.FLOOR_PCT, M.CAP_DELAY = 50, 4
M.RELAX_AFTER, M.RELAX_PCT, M.RELAX_DELAY = 5, 5, 0.25

function M.new()
    local self = { pct_off = 0, delay_add = 0, clean = 0, strikes = 0, pending = nil, last = nil }

    --- The values to use now. base_pct (50..100) and base_delay (seconds) are the sliders.
    function self.effective(base_pct, base_delay, learning)
        base_pct, base_delay = tonumber(base_pct) or 80, tonumber(base_delay) or 1
        if not learning then return base_pct, base_delay end
        local pct = math.max(math.min(M.FLOOR_PCT, base_pct), base_pct - self.pct_off)
        local delay = math.min(math.max(M.CAP_DELAY, base_delay), base_delay + self.delay_add)
        return pct, delay
    end

    --- An area spell went out. held: { [guid] = unit } of the enemies the tank held at that moment.
    function self.area_cast(now, held)
        if type(held) ~= "table" or next(held) == nil then return end
        self.pending = { at = tonumber(now) or 0, held = held }
    end

    --- Once per update tick. victim(unit) -> GUID the enemy attacks (nil unknown). Returns "strike",
    --- "clean" or nil (nothing decided yet).
    function self.observe(now, victim, my_guid)
        local p = self.pending
        if not p or not my_guid then return nil end
        now = tonumber(now) or 0
        for _, u in pairs(p.held) do
            local ok, g = pcall(victim, u)
            if ok and g ~= nil and g == my_guid then
                self.pending, self.clean = nil, 0
                self.strikes = self.strikes + 1
                self.pct_off = math.min(100, self.pct_off + M.STEP_PCT)
                self.delay_add = self.delay_add + M.STEP_DELAY
                self.last = "strike"
                return "strike"
            end
        end
        if now - p.at < M.STRIKE_WINDOW_S then return nil end
        self.pending = nil
        self.clean = self.clean + 1
        if self.clean >= M.RELAX_AFTER then
            self.clean = 0
            self.pct_off = math.max(0, self.pct_off - M.RELAX_PCT)
            self.delay_add = math.max(0, self.delay_add - M.RELAX_DELAY)
        end
        self.last = "clean"
        return "clean"
    end

    function self.reset()
        self.pct_off, self.delay_add, self.clean, self.strikes, self.pending, self.last = 0, 0, 0, 0, nil, nil
    end

    --- One line for the Casting tab.
    --- Two short lines for the Casting tab: the values in use, then what learning did.
    function self.summary(base_pct, base_delay, learning)
        local pct, delay = self.effective(base_pct, base_delay, learning)
        local values = string.format("Area threat limit %d%%, pull delay %.1f s", pct, delay)
        if not learning then return values, "Learning off: the sliders as set." end
        if self.pct_off == 0 and self.delay_add == 0 then return values, "No aggro taken yet." end
        return values, string.format("Aggro taken %d time%s, %d of %d clean to relax.",
            self.strikes, self.strikes == 1 and "" or "s", self.clean, M.RELAX_AFTER)
    end

    return self
end

return M
