-- ============================================================================
-- Master Farmer - Polestar Party
-- plan: what this client does this tick, as leader or follower (required as "party/plan")
-- ============================================================================
-- PURE. No core call, no require of anything that reads core at load (party/constants, party/roster -> party/wire only), and the
-- only clock is ctx.now. Every client runs it on its own roster and reaches its own decision. The leader is the game's party
-- leader (party/roster.leader, follow-up F): set before Start, never elected here.
--
--   plan.new_state()          -> State   a fresh table; it holds only the leader's wait-budget bookkeeping
--   plan.decide(ctx, state)   -> Decision
--
--   Ctx = { now, me: Member, members: Member[], leader: Member|nil, holdings: Holding[], mode: integer,
--           leash: integer|nil   the leash's outer edge L (10..20 yd; nil = 15); every distance below is C.ranges(L)
--           gather: boolean|nil  the party's first leader tick (party.lua): the far wait starts beyond leader_ranges(L).release
--           -- injected readers (Task 12 supplies the real ones; every one may be absent, and nil always means "unknown"):
--           dist(a, b)         -> yards between two Members, nil when unknown
--           finish_dist(q)     -> yards from the LEADER to quest q's finish NPC, nil when unknown
--           pickup()           -> quest id: a quest the leader holds that I do not, whose start NPC is within ranges.turnin of the
--                                 leader (nil = none / unknown)
--           busy()             -> { action = "accept"|"turnin"|"do", quest = integer } | nil: a hand-in / accept / quest-object
--                                 task of this client that has started and is not finished (party.lua P.busy, at most BUSY_MAX s old)
--           targets_near(h)    -> are the objective targets of Holding h within DO_RANGE of the leader (nil = unknown)
--           leader_holds(q)    -> does the leader still hold quest q (nil = unknown)
--           observed(member)   -> the wire record (party/wire Observed: dead, mana, ...) or nil
--           in_combat(member)  -> boolean | nil
--           resting(member)    -> boolean | nil   0.2.45: the member eats / drinks / lies in a Cozy Sleeping Bag (party.lua)
--           turnin_near()      -> quest id | nil  0.2.48: a completed quest of mine whose finish NPC is within C.TURNIN_NEAR of me
--           handing_in(member) -> boolean | nil   0.2.48: that member holds a completed quest whose finish NPC is within
--                                                 C.TURNIN_NEAR of it (party.lua reads its MFParty Q lines) }
--   Holding = { quest_id, mode = "DO"|"ASSIST", complete: boolean, blocked: boolean|nil }
--       blocked: the follower's quest log is full (informational: it never changes a decision, see below).
--   Decision = { role = "solo"|"leader"|"follower",
--                action = "advance"|"wait"|"follow"|"assist"|"do"|"turnin"|"accept"|"recover"|"hold"|"corpse"|"rest",
--                reason: string, target_quest: integer|nil, wait_until: number|nil,
--                target_key: string|nil   0.2.45: the dead / resting member a "corpse" / "rest" action or a leader's
--                                         "dead" / "rest" wait walks to (party.lua finds the place) }
--   A new Decision table is returned on every call. decide mutates only `state`, never ctx, its members or its holdings.
--
-- Order:
--   solo      fewer than 2 live members (roster.live: online, not a stale held entry), or ctx.mode == 0
--             -> advance ("alone" | "mode off"). Because this comes first, a 2-member party whose partner is
--             offline goes on alone; the "offline" wait below can only fire with 3 or more members.
--   hold      no leader known (3+ members and no MFParty lead flag, follow-up F) -> follower "hold" with the reason
--             "leader unknown - set Role or Leader name (Party tab)": the caller fights back, stops its own walk and runs no guide.
--   leader    (me.key == leader.key; KEYS are compared, never the tables) -> advance, unless a wait reason holds:
--             "dead"    a live follower whose wire record says dead == true. 0.2.45: never released by the budget (the
--                       user: "remain until the party member is alive"); target_key = that member (party.lua walks to its corpse)
--             "rest"    0.2.45 a live follower resting (ctx.resting: eating / drinking / Cozy Sleeping Bag). Never released by
--                       the budget (a bag hold is 180 s); target_key = that member (party.lua walks within 5 yd of it)
--             "turnin"  0.2.48 a live follower handing in (ctx.handing_in) no farther than C.BUSY_FAR: the leader walks to stay within
--                     its leash of it (party.lua) until it is done; budget C.TURNIN_FOLLOW_BUDGET; target_key = that member
--           "offline" a follower listed offline (roster keeps it OFFLINE_HOLD seconds; a stale held entry is ignored)
--             "map"     a live follower whose map_id and the leader's are both known and differ, at no known distance
--                       (0.2.44: a known distance is measured between visible units, so it is the same map)
--             "fight"   (0.2.39) a live follower KNOWN to be in combat while the leader is KNOWN to be out of it: the leader
--                       stands by instead of walking away (party.lua helps it first when it can reach the follower's attackers)
--             "far"     a live follower with a KNOWN distance farther than leader_ranges(L).wait (L + WAIT_SLACK = 20 yd at the default, 0.2.46;
--                       exactly that is near). 0.2.39 (user: "the leader to wait on the follower to be within leash distance"):
--                       the leader's distances come from its own leash L; a follower stops inside its band (below L), so the
--                       wait always releases.
--                       A running (unreleased) far wait HOLDS while any follower is farther than leader_ranges(L).release (L):
--                       every member runs at the same speed, so a follower that fell behind only closes the gap while the
--                       leader stands. Released by its budget, it holds nothing (the trigger is ranges.wait again).
--                       SETTLED (0.2.39): a held wait also ends for a follower within C.LEASH_MAX (20 yd: a standing follower
--                       with the widest leash stands anywhere up to it) whose distance has not dropped by C.SETTLE_GAIN yd for C.SETTLE s: its own leash is wider
--                       than the leader's, so it stops inside its band but beyond the leader's release (the leader cannot see a
--                       follower's L). That distance is LEARNED (state.waits.calm, the largest so far): from then on the
--                       member's release is max(L, learned) and its wait trigger max(wait, learned + WAIT_SLACK), while I lead.
--                       THE GATHER (follow-up F): with ctx.gather (the party's first leader tick) the trigger is leader_ranges(L).release,
--                       so the party starts together. It replaces the start-up role of the removed FORM pause: a follower
--                       that starts between ranges.far and ranges.wait would follow at the leader's own speed and never close.
--             "mana"    a live follower at or below MANA_LOW percent while the leader AND the follower are KNOWN to be out of combat
--             Each reason has its own budget in `state`: the first tick it is seen starts it, it is released once WAIT_BUDGET
--             seconds have passed (now - start >= WAIT_BUDGET), and it is not started again until the reason has been absent
--             for one decide call. All active reasons count from their own start, whether or not they are the reported one.
--             The reported reason is the first active unreleased one in the order above; wait_until is its budget end.
--             A member about whom nothing is known (no wire record, nil distance, nil dead/mana/map, unknown combat) NEVER
--             causes a wait. A follower with a full quest log (wire result "full", Holding.blocked) is NOT a wait reason.
--             The bookkeeping is forgotten when this client is not the leader or is solo.
--   follower  first match wins:
--             dead (observed(me).dead == true)                                 -> recover
--             0.2.45 another live member dead (observed(m).dead == true)       -> corpse (target_key = m.key): walk to its
--                                                                                 corpse and stay until it is alive
--             0.2.45 another live member resting (ctx.resting(m) == true)      -> rest (target_key = m.key): stand within 5 yd
--             a task in progress (ctx.busy: accept / turnin / do) and the leader no farther than C.BUSY_FAR on the same map
--                                                                              -> that task again (user 2026-12-05: "Pause following
--                                                                                 to ensure these tasks are complete"); the leader
--                                                                                 waits for the follower meanwhile (> 20 yd)
--             0.2.48 ctx.turnin_near() -> q and the leader no farther than C.BUSY_FAR -> turnin (target_quest = q)
--           farther than ranges.far from the leader (known distance), or on another map than the leader (both known)
--                                                                              -> follow
--             a Holding with complete and finish_dist(q) <= ranges.turnin      -> turnin (target_quest = q)
--             ctx.pickup() -> a quest to accept at its start NPC                -> accept (target_quest = q)
--             a DO Holding, not complete, leader_holds(q) ~= false and targets_near(h) == true
--                                                                              -> do (target_quest = q)
--             otherwise                                                        -> assist (fight the leader's target, else stay
--                                                                                 near the leader; the caller does that)
--             A DO Holding the leader no longer holds (leader_holds == false) is never "do" and never keeps the follower
--             waiting: it is treated as ASSIST. A follower never returns "wait".
--
-- 0.2.49 (user 2026-12-11) - the distances are fixed (party/constants ranges(), no leash slider; ctx.leash is ignored):
--   LEADER  "far"   a live follower with a KNOWN distance farther than ranges().wait (15) and nearer than ranges().catchup
--                   (200): the leader waits until it is within ranges().release (15) - the user's rule for a follower within
--                   ranges().near (50), carried on to 200 yd because both run at one speed: a follower 50-200 yd behind a
--                   walking leader would never close the gap (harness: fixed_follow_duo_follower_40_behind, 60 yd for the whole
--                   route). WAIT_BUDGET still frees a leader from a follower that never comes. 200 yd or more is the follower's
--                   catch-up (hearth / flight / teleport): the leader goes on. The SETTLED / LEARNED LEASH rules are gone.
--           "map"   removed: a follower on another map at no known distance is not within 50 yd (object range is wider).
--           "fight" target_key = the fighting follower: party.lua walks the leader to it and helps (user: "If the Leader is NOT in
--                   combat and the Follower is in combat the Leader should ALWAYS assist the Follower").
--   FOLLOWER "catchup" (after the busy / turn-in rules, before "follow"): the leader CATCHUP_FAR (200) yd or more away (ctx.dist,
--                   or ctx.leader_far() -> straight yards across map ids, math.huge on another continent), or on
--                   another map at no known distance; while ctx.catching (the catch-up already runs) it holds down to
--                   CATCHUP_RELEASE (150) yd. party.lua runs party/catchup (the quickest way: walk / trip / flight / Hearthstone /
--                   Mage teleport).
--            "follow" farther than ranges().far (30).
-- ============================================================================

local C = require("party/constants")
local roster = require("party/roster")

local plan = {}

-- Report order of the wait reasons, and the fixed text of each.
local ORDER = { "dead", "rest", "turnin", "offline", "fight", "far", "mana", "health" }   -- 0.2.49: no "map" wait; 0.2.51 health
-- 0.2.45: reasons the budget never releases - they end by themselves (the member revives / stands up)
local NO_BUDGET = { dead = true, rest = true, fight = true }   -- 0.2.49: a fighting follower is ALWAYS helped (user)
local WAIT_TEXT = {
    dead = "follower dead",
    rest = "follower resting",
    turnin = "follower handing in",
    offline = "follower offline",
    fight = "follower in combat",
    far = "follower far",
    mana = "follower low mana",
    health = "follower low health",
}

function plan.new_state()
    return { waits = {} }
end

local function decision(role, action, reason, target_quest, wait_until, target_key)
    return { role = role, action = action, reason = reason, target_quest = target_quest, wait_until = wait_until,
        target_key = target_key }
end

--- An injected reader's answer, nil when it is absent.
local function read(fn, ...)
    if type(fn) ~= "function" then return nil end
    return fn(...)
end

--- A held roster entry older than the empty-read grace: not worth acting on (the same test as roster.live).
local function stale(m, now)
    return m.held == true and type(now) == "number" and type(m.seen_at) == "number" and now - m.seen_at > C.EMPTY_READ_GRACE
end

local function number(n)
    return type(n) == "number" and n or nil
end

--- The wait reasons active right now: reason -> true (or the member's key for dead / rest / turnin / fight).
-- 0.2.71: is member `key` closing in on the leader? The distance is sampled every 1..3 s (waits._track, kept across ticks);
-- nil until two samples compare (a first sight is neither).
local function closing(waits, key, d, now)
    local tr = waits._track
    if type(tr) ~= "table" then tr = {} waits._track = tr end
    local s = tr[key]
    if not s or now - s.t > 3 or now < s.t then
        tr[key] = { d = d, t = now, closing = nil }
        return nil
    end
    if now - s.t < 1 then return s.closing end
    local c = d < s.d - C.CLOSING_YD
    tr[key] = { d = d, t = now, closing = c }
    return c
end

local function active_reasons(ctx, waits, R)
    local now, me = ctx.now, ctx.me
    local active = {}
    for _, m in ipairs(ctx.members) do
        if m.key ~= ctx.leader.key and not stale(m, now) then
            if m.online == false then
                active.offline = true
            else
                local seen = read(ctx.observed, m)
                local dead = type(seen) == "table" and seen.dead == true
                if dead then active.dead = active.dead or m.key end
                if not dead and read(ctx.resting, m) == true then active.rest = active.rest or m.key end
                local d = number(read(ctx.dist, me, m))
                -- 0.2.48: a follower handing in a completed quest within C.TURNIN_NEAR of it: the leader follows it there
                if not dead and read(ctx.handing_in, m) == true and not (d and d > C.BUSY_FAR) then
                    active.turnin = active.turnin or m.key
                end
                -- 0.2.49 (user: "If the Leader is NOT in combat and the Follower is in combat the Leader should ALWAYS assist"):
                -- the fighting follower's key - party.lua walks to it and fights its attackers
                -- 0.2.56 (log 2026-12-11 17:04:24: "Leader waits: follower far" while the follower fought 3 enemies - the leader
                -- was still flagged in combat after its own kill): a fighting member is the wait whatever my own combat flag
                if not dead and read(ctx.in_combat, m) == true then
                    active.fight = active.fight or m.key
                end
                -- 0.2.49 (user: "When the follower is =< 50 yards of the Leader then the Leader should wait for the follower to
                -- get within =< 15 yards before resuming"): beyond the release and short of the catch-up distance (see the header)
                -- 0.2.71 (user 2026-12-12: "wait only past 30 yd"): a new wait starts beyond C.LEADER_WAIT_START for a follower that is
                -- not closing in; a running wait holds until it is within R.wait. A follower on a floor the walk cannot reach
                -- (ctx.floor_gap, party.floor_gap) is not waited for (user: "stop waiting, carry on").
                if d then
                    local near_in = closing(waits, m.key, d, now)
                    if d > R.wait and d < R.catchup and read(ctx.floor_gap, m) ~= true then
                        local running = type(waits.far) == "table"
                        -- a first sight (closing unknown) beyond C.LEADER_WAIT_START waits; the party's first leader tick (ctx.gather)
                        -- gathers from R.wait on, as before
                        if running or ctx.gather == true or (d > C.LEADER_WAIT_START and near_in ~= true) then active.far = true end
                    end
                end
                local mana = type(seen) == "table" and number(seen.mana) or nil
                if mana and mana <= C.MANA_LOW and read(ctx.in_combat, me) == false and read(ctx.in_combat, m) == false then
                    active.mana = true
                end
                -- 0.2.51 (logs 2026-12-11 14:22 / 14:36: two party wipes, the next pull started with the follower hurt): no new
                -- pull while a follower out of combat is at C.HEALTH_LOW % health or less
                local hp = type(seen) == "table" and number(seen.hp) or nil
                if hp and hp <= C.HEALTH_LOW and read(ctx.in_combat, me) == false and read(ctx.in_combat, m) == false then
                    active.health = true
                end
            end
        end
    end
    return active
end

local function decide_leader(ctx, state, R)
    local waits = state.waits
    if type(waits) ~= "table" then waits = {} state.waits = waits end
    local active = active_reasons(ctx, waits, R)
    local shown, until_at
    for _, reason in ipairs(ORDER) do
        if not active[reason] then
            waits[reason] = nil
        else
            local w = waits[reason]
            if not w then
                w = { since = ctx.now, released = false }
                waits[reason] = w
            end
            local budget = reason == "turnin" and C.TURNIN_FOLLOW_BUDGET or C.WAIT_BUDGET
            if not NO_BUDGET[reason] and not w.released and ctx.now - w.since >= budget then w.released = true end
            if not w.released and not shown then
                shown, until_at = reason, (not NO_BUDGET[reason]) and w.since + budget or nil
            end
        end
    end
    if shown then
        local key = type(active[shown]) == "string" and active[shown] or nil
        return decision("leader", "wait", WAIT_TEXT[shown], nil, until_at, key)
    end
    return decision("leader", "advance", "party ready")
end

local function decide_follower(ctx, R)
    local me, leader = ctx.me, ctx.leader
    local mine = read(ctx.observed, me)
    if type(mine) == "table" and mine.dead == true then
        return decision("follower", "recover", "dead")
    end
    -- 0.2.45 (user 2026-12-10): a dead member's corpse first, then a resting member - whoever it is (the leader included)
    local resting_key
    for _, m in ipairs(ctx.members) do
        if m.key ~= me.key and m.online ~= false and not stale(m, ctx.now) then
            local seen = read(ctx.observed, m)
            if type(seen) == "table" and seen.dead == true then
                return decision("follower", "corpse", "party member dead - at the corpse", nil, nil, m.key)
            end
            if resting_key == nil and read(ctx.resting, m) == true then resting_key = m.key end
        end
    end
    if resting_key then return decision("follower", "rest", "party member resting - within 5 yd", nil, nil, resting_key) end
    local d = number(read(ctx.dist, me, leader))
    -- 0.2.51 (log 2026-12-11 14:18:47: the leader 7 yd away across the Loch Modan / Badlands border had no ctx.dist, so "another
    -- map" started a catch-up trip): a known straight distance across map ids stands in for it
    if d == nil then
        local across = number(read(ctx.leader_far))
        if across and across < math.huge then d = across end
    end
    local mymap, leadermap = number(me.map_id), number(leader.map_id)
    local busy = read(ctx.busy)
    if type(busy) == "table" and (busy.action == "accept" or busy.action == "turnin" or busy.action == "do")
        and not (d == nil and mymap and leadermap and mymap ~= leadermap) and not (d and d > C.BUSY_FAR) then
        return decision("follower", busy.action, "finishing a quest task", number(busy.quest))
    end
    -- 0.2.48 (user 2026-12-10): a completed quest whose finish NPC is within C.TURNIN_NEAR of me: walk there and hand it in
    -- (before the far follow; the leader follows me there, plan wait "turnin"), while the leader is within C.BUSY_FAR
    local near_q = number(read(ctx.turnin_near))
    if near_q and not (d and d > C.BUSY_FAR) and not (d == nil and mymap and leadermap and mymap ~= leadermap) then
        return decision("follower", "turnin", "quest done near me", near_q)
    end
    -- 0.2.49: the leader CATCHUP_FAR yd or more away (held down to CATCHUP_RELEASE while the catch-up runs), or on another map at
    -- no known distance: the quickest way to it (party/catchup)
    local catch_at = ctx.catching == true and C.CATCHUP_RELEASE or R.catchup
    -- ctx.leader_far: straight yards across map ids (world coordinates; math.huge on another continent) - a leader that
    -- teleported / sailed / flew away has no ctx.dist (different maps) but a known place
    local far = number(read(ctx.leader_far))
    if (d and d >= catch_at) or (far and far >= catch_at) or (d == nil and mymap and leadermap and mymap ~= leadermap) then
        return decision("follower", "catchup", d and "leader far away" or "leader on another map")
    end
    if d and d > R.far then
        return decision("follower", "follow", "far from leader")
    end
    local holdings = type(ctx.holdings) == "table" and ctx.holdings or {}
    for _, h in ipairs(holdings) do
        if h.complete == true then
            local f = number(read(ctx.finish_dist, h.quest_id))
            if f and f <= R.turnin then
                return decision("follower", "turnin", "quest done at the leader", h.quest_id)
            end
        end
    end
    local pick = number(read(ctx.pickup))
    if pick then return decision("follower", "accept", "quest to accept near the leader", pick) end
    for _, h in ipairs(holdings) do
        if h.mode == "DO" and h.complete ~= true and read(ctx.leader_holds, h.quest_id) ~= false
            and read(ctx.targets_near, h) == true then
            return decision("follower", "do", "quest targets near the leader", h.quest_id)
        end
    end
    return decision("follower", "assist", "assist the leader")
end

function plan.decide(ctx, state)
    if type(state) ~= "table" then state = plan.new_state() end
    local function solo(reason)
        state.waits = {}
        return decision("solo", "advance", reason)
    end
    if type(ctx) ~= "table" or type(ctx.me) ~= "table" or type(ctx.members) ~= "table" then return solo("alone") end
    if ctx.mode == 0 then return solo("mode off") end
    if #roster.live(ctx.members, ctx.now) < 2 then return solo("alone") end
    if type(ctx.leader) ~= "table" or ctx.leader.key == nil then
        state.waits = {}
        return decision("follower", "hold", "leader unknown - set Role or Leader name (Party tab)")
    end
    local R = C.ranges()
    if ctx.me.key == ctx.leader.key then
        return decide_leader(ctx, state, C.leader_ranges())   -- 0.2.49: wait for a follower 15..50 yd away until within 15
    end
    state.waits = {}
    return decide_follower(ctx, R)
end

return plan
