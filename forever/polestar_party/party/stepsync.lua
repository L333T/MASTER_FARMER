-- ============================================================================
-- Master Farmer - Polestar Party
-- party/stepsync.lua - the member furthest behind in the Polestar guide leads
-- ============================================================================
-- 0.2.89 (user 2026-12-14: "Create logic to keep the Party members on the same quests at the same time, If one player is behind
-- then change party leader to that player and catch up on quests. Make sure both players complete quests and advance through the
-- Polestar Questing addon together").
--
-- Every member publishes its Polestar guide id and LIVE step (the first step not done or skipped for that character) in the
-- G line (MFParty addon or the [MF] whisper, party/wire: rec.guide_id, rec.step). The leader runs this each party tick:
--   * a member on the SAME guide whose live step is lower than mine is BEHIND;
--   * behind for M.HOLD s in a row (two members finish a step a few seconds apart; that is not "behind"), and nobody is in
--     combat, dead, on a ship / flight trip, or looting -> I hand the group lead to the member furthest behind
--     (core.party.promote(name): the game's "Promote to Leader"; only the leader may);
--   * the new leader then quests its own Polestar steps; I follow, help it fight, take its shared quests and hand mine in
--     beside it (the follower half of Polestar Party), so it catches up while I wait at my step;
--   * once it reaches my step it is not behind any more and nothing changes; if I fall behind later, it hands the lead back
--     the same way. At most one hand-over per M.GAP s from this client, so two members never trade the lead back and forth.
-- Only with Role = Auto on this client (a forced Leader keeps the lead; a forced Follower never leads). The other client must be
-- on Role Auto too to take the lead: with Follower forced there it would keep following me.
-- API (selected stub core.lua): core.party.promote(name) -> boolean (false outside a group / not the leader);
-- core.addons.polestar.get_guide() -> { id, live_step, ... } (zero-valued when no guide).
-- ============================================================================
local M = {}

M.HOLD = 20          -- s a member must stay behind before the lead moves
M.GAP = 120          -- s between two hand-overs from this client
M.MIN_STEPS = 1      -- steps behind that count
-- 0.2.94 (audit docs/POLESTAR_PARTY_TWO_CLIENT_AUDIT_2026-12-15.md E1: 33 promotes of "Mister-Bisket" answered true, the lead
-- never moved): core.party.promote answers true when the client was ASKED (core.lua:3980); the game then says who leads and
-- core.party.is_leader (core.lua:3971) reads it, through roster.leader -> ctx.lead. A hand-over is confirmed only when I stop
-- leading within CONFIRM_S; otherwise it failed: the next try waits GAP * 2^fails, and after MAX_FAILS failures for the same
-- behind-state (member, its step, my step) no more tries until that state changes.
M.CONFIRM_S = 10
M.MAX_FAILS = 3
M.BACKOFF_MAX = 1800
-- 0.2.95 (audit L1: the follower's own step "item Kodo Kombobulator" stood all night; the follower never runs the guide and the
-- hand-over never took): after MAX_FAILS unconfirmed hand-overs the leader WAITS at its own step (M.hold_for -> party.lua "Leader
-- waits") while that member is still behind, at most STOP_HOLD s - long enough to promote it by hand - then quests on.
M.STOP_HOLD = 600
-- 0.3.4 (audit 2026-12-15 C/D): a step report older than STEP_MAX_AGE s is not used (MFParty resends G every 20 s, the [MF]
-- line every 30 s; a member that closed its guide stops sending), and a member's step is never compared by its number: its
-- quest work (G line hint) is placed in MY plan of the guide (party/stephint), since Polestar plans a guide per character.
-- A member whose step cannot be placed is not behind (logged once per member and step).
M.STEP_MAX_AGE = 90

local S = { since = {}, last = -1e9, said = nil, pending = nil, fails = 0, block_until = -1e9, stopped = nil,
    hold = nil, unplaced = {} }

local reported = {}
local function report(where, err)
    if reported[where] then return end
    reported[where] = true
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.error) == "function" then pcall(el.error, "stepsync." .. where, err) end
end
local function trail(fmt, ...)
    local ok, el = pcall(require, "errorlog")
    if ok and type(el) == "table" and type(el.trail) == "function" then pcall(el.trail, "party", fmt, ...) end
end

--- My Polestar guide id and live step, or nil.
function M.my_step()
    local addons = type(core) == "table" and core.addons or nil
    local ns = type(addons) == "table" and addons.polestar or nil
    if type(ns) ~= "table" or type(ns.get_guide) ~= "function" then return nil end
    local ok, g = pcall(ns.get_guide)
    if not ok then report("get_guide", g) return nil end
    if type(g) ~= "table" then return nil end
    local gid, step = tostring(g.id or ""), tonumber(g.live_step)
    if gid == "" or not step or step < 1 then return nil end
    return gid:gsub("[%c|~]", ""), math.floor(step)
end

--- The member furthest behind me on my guide: member, its step (pure on its inputs). peers = { { m = member, gid, step } }.
function M.furthest_behind(my_gid, my_step, peers)
    if type(my_gid) ~= "string" or type(my_step) ~= "number" or type(peers) ~= "table" then return nil end
    local best, best_step
    for _, p in ipairs(peers) do
        if type(p) == "table" and p.gid == my_gid and type(p.step) == "number" and my_step - p.step >= M.MIN_STEPS then
            if best == nil or p.step < best_step
                or (p.step == best_step and tostring(p.m and p.m.key) < tostring(best.m and best.m.key)) then
                best, best_step = p, p.step
            end
        end
    end
    return best and best.m or nil, best_step
end

local function forever()
    return type(MASTER_FARMER) == "table" and MASTER_FARMER.game_id == "forever"
end

--- The unit's surname (game_object:get_surname, game_object.lua:321: on Forever UnitName's second value is the surname, and
--- get_party_members puts it in `realm`), or "".
local function surname(m)
    local u = type(m) == "table" and m.unit or nil
    if u == nil then return "" end
    local ok, v = pcall(function() return u:get_surname() end)
    return ok and type(v) == "string" and v or ""
end

--- The name core.party.promote is given. 0.2.94 (audit E1): on Forever the roster's `realm` is the member's SURNAME
--- ("Mister" + "Bisket"), and "Mister-Bisket" names a Name-Realm nobody has - the bare name is sent there. Elsewhere a
--- cross-realm member stays "Name-Realm".
function M.promote_name(m)
    local name = tostring(m.name or "")
    local realm = tostring(m.realm or "")
    if realm == "" or forever() or (realm ~= "" and surname(m) == realm) then return name end
    local okw, wire = pcall(require, "party/wire")
    local mine = okw and type(wire) == "table" and type(wire.local_realm) == "function" and wire.local_realm() or ""
    if realm ~= "" and realm ~= mine then return name .. "-" .. realm end
    return name
end

--- 0.3.4: member record `rec` -> its live step in MY plan of the guide, or nil and why ("old", "no work", "not found").
--- `place(hint, near, now)` (optional, tests) replaces party/stephint.place.
function M.place(rec, now, place)
    if type(rec) ~= "table" or type(rec.step) ~= "number" then return nil, "no step" end
    if type(rec.step_at) ~= "number" or type(now) ~= "number" or now < rec.step_at or now - rec.step_at > M.STEP_MAX_AGE then
        return nil, "old"
    end
    if type(rec.hint) ~= "table" then return nil, "no work" end
    if place == nil then
        local ok, sh = pcall(require, "party/stephint")
        if not ok or type(sh) ~= "table" or type(sh.place) ~= "function" then report("stephint", sh) return nil, "no work" end
        place = sh.place
    end
    local ok, at = pcall(place, rec.hint, rec.step, now)
    if not ok then report("place", at) return nil, "not found" end
    if type(at) ~= "number" then return nil, "not found" end
    return at
end

--- The leader's tick. ctx = { me, lead, members, now, player, wire_get(key), busy() -> reason|nil, in_combat(m), dead(m) }.
--- Returns the member promoted (a table) when the lead was handed over this tick, else nil, and a reason string.
function M.tick(ctx)
    if type(ctx) ~= "table" or type(ctx.me) ~= "table" or type(ctx.lead) ~= "table" or ctx.lead.key ~= ctx.me.key then
        S.since = {}
        if S.pending and type(ctx) == "table" and type(ctx.lead) == "table" then
            trail("stepsync: lead hand-over to %s confirmed (the game says I no longer lead)", S.pending.name)
            S.pending, S.fails, S.stopped = nil, 0, nil
        end
        S.hold = nil
        return nil, "not leader"
    end
    local now0 = ctx.now or 0
    if S.pending then
        if now0 >= S.pending.t and now0 - S.pending.t < M.CONFIRM_S then return nil, "confirming" end
        S.fails = S.fails + 1
        local wait = math.min(M.BACKOFF_MAX, M.GAP * 2 ^ S.fails)
        S.block_until = now0 + wait
        trail("stepsync: lead hand-over to %s did not take effect in %d s (I still lead) - failure %d of %d, next try in %d s",
            S.pending.name, M.CONFIRM_S, S.fails, M.MAX_FAILS, wait)
        if S.fails >= M.MAX_FAILS then
            S.stopped = S.pending.state
            S.hold = { name = S.pending.who or S.pending.name, t = now0, said = false }
            trail("stepsync: %d hand-overs to %s did not take effect - no more tries until its guide step or mine changes",
                S.fails, S.pending.name)
        end
        S.pending = nil
        return nil, "not confirmed"
    end
    local okr, opts = pcall(require, "party/opts")
    local role = okr and type(opts) == "table" and type(opts.role) == "function" and opts.role() or "auto"
    if role ~= "auto" then S.hold = nil return nil, "role " .. tostring(role) end
    local now = ctx.now or 0
    local gid, step = M.my_step()
    if not gid then S.hold = nil return nil, "no guide" end
    local peers = {}
    for _, m in ipairs(ctx.members or {}) do
        if type(m) == "table" and m.is_self ~= true and m.online ~= false and m.key ~= nil then
            local rec = ctx.wire_get and ctx.wire_get(m.key) or nil
            if type(rec) == "table" and rec.guide_id ~= nil and type(rec.step) == "number" and tostring(rec.guide_id) == gid then
                local at, why = M.place(rec, now, ctx.place)
                if at then
                    S.unplaced[m.key] = nil
                    peers[#peers + 1] = { m = m, gid = gid, step = at }
                elseif why ~= "old" then
                    local sig = tostring(rec.step) .. "#" .. why
                    if S.unplaced[m.key] ~= sig then
                        S.unplaced[m.key] = sig
                        trail("stepsync: %s's step %d cannot be placed in my plan of the guide (%s) - not compared, no hand-over",
                            tostring(m.name), rec.step, why == "no work" and "its line carries no quest work: MFParty 0.4.1+ or the [MF] line"
                            or "no step of mine has its quest work")
                    end
                end
            end
        end
    end
    local m, at = M.furthest_behind(gid, step, peers)
    local live = {}
    if m then live[m.key] = true end
    for k in pairs(S.since) do if not live[k] then S.since[k] = nil end end
    if not m then
        if S.hold then trail("stepsync: %s is no longer behind - the leader quests on", S.hold.name) end
        S.said, S.hold, S.stopped = nil, nil, nil
        return nil, "nobody behind"
    end
    S.since[m.key] = S.since[m.key] or now
    if S.said ~= m.key .. "#" .. at .. "#" .. step then
        S.said = m.key .. "#" .. at .. "#" .. step
        trail("stepsync: %s is behind on the guide (its step is my step %d, mine %d)", tostring(m.name), at, step)
    end
    if now - S.since[m.key] < M.HOLD then return nil, "behind, waiting" end
    local state = m.key .. "#" .. at .. "#" .. step
    if S.stopped then
        if S.stopped == state then return nil, "hand-over failed" end
        S.stopped, S.fails, S.hold = nil, 0, nil
    end
    if now < S.block_until then return nil, "hand-over back-off" end
    if now - S.last < M.GAP and now >= S.last then return nil, "hand-over gap" end
    if ctx.in_combat and (ctx.in_combat(ctx.me) or ctx.in_combat(m)) then return nil, "combat" end
    if ctx.dead and (ctx.dead(ctx.me) or ctx.dead(m)) then return nil, "dead" end
    local busy = ctx.busy and ctx.busy() or nil
    if busy then return nil, tostring(busy) end
    local party = type(core) == "table" and core.party or nil
    if type(party) ~= "table" or type(party.promote) ~= "function" then report("promote", "core.party.promote missing") return nil, "no api" end
    local name = M.promote_name(m)
    if name == "" then return nil, "no name" end
    S.last = now
    local ok, res = pcall(party.promote, name)
    if not ok then report("promote", res) return nil, "error" end
    -- 0.3.3: an accepted promote also goes through the leader's MFParty addon (party/pchat.promote: "[MF] P~<name>" ->
    -- PromoteToLeader); a refused one (outside a group / not the leader, core.lua) is refused there too
    local viaaddon = false
    if res == true then
        local okp, pc = pcall(require, "party/pchat")
        viaaddon = okp and type(pc) == "table" and type(pc.promote) == "function" and pc.promote(tostring(m.name or name)) == true
    end
    trail("stepsync: lead to %s (guide step %d, mine %d) -> %s%s", name, at, step, tostring(res),
        viaaddon and " (and asked of the MFParty addon)" or "")
    if res ~= true then return nil, "refused" end
    S.since = {}
    S.pending = { name = name, who = tostring(m.name or name), t = now, state = state }
    return m, "promoted"
end

--- 0.2.95 (L1): the name of the member the leader waits for after failed hand-overs, or nil (none, or STOP_HOLD s are over).
function M.hold_for(now)
    local h = S.hold
    if type(h) ~= "table" or type(now) ~= "number" then return nil end
    if now < h.t or now - h.t >= M.STOP_HOLD then
        if not h.over then
            h.over = true
            trail("stepsync: waited %d s for %s at my step - questing on (promote it by hand to let it catch up)", M.STOP_HOLD, h.name)
        end
        return nil
    end
    return h.name
end

function M.reset()
    S.since, S.last, S.said, S.pending, S.fails, S.block_until, S.stopped, S.hold = {}, -1e9, nil, nil, 0, -1e9, nil, nil
    S.unplaced = {}
end
M._S = S

return M
