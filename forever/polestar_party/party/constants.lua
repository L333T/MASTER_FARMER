-- ============================================================================
-- Master Farmer - Polestar Party
-- Shared numbers of the party modules (required as "party/constants")
-- ============================================================================
-- Distances are world yards, times are seconds on the product clock (izi.now).
-- The values are the plan's Global Constraints; change them there first.
-- Follow-up C (2026-12-05, user: "have the follower party members stay closer to the party leader, with a tighter leash"): the
-- leash became 20 / 8 yd, fights and objective targets at most 30 yd from the leader, the leader waits for a follower beyond
-- 25 yd until it is back within 8 yd (every member runs at the same speed: only a wait closes a gap; party/plan).
-- Follow-up F (2026-12-05): a UI slider sets the follow distance; the distances a client uses come from ranges(L).
-- 0.2.39 (2026-12-09, user: "the following player stays within 8-15 yard distance of the leader, and logic for the leader to wait
-- on the follower to be within leash distance"): L is now the leash's OUTER edge (the "Leash: farthest from the leader (yd)" slider,
-- settings.party_leash, 10..20, default 15) and LEASH_INNER (8 yd) its inner edge. The follower keeps between the two (goal = the
-- middle, behind the leader); the leader waits for a follower beyond L + WAIT_SLACK until it is back within L.
-- The election numbers (ROSTER_STABLE, PROVISIONAL_MAX, LEADER_STICKY_GAP) and FOLLOW_OFFSET are gone: the group and its leader
-- are set in the game before Start and do not change while the product runs.
-- 0.2.49 (user 2026-12-11): "Create more intelligent Leader and Follower logic, recode any Follower logic remove any minimum
-- distance settings. ... When the follower is =< 50 yards of the Leader then the Leader should wait for the follower to get within
-- =< 15 yards before resuming." The leash slider (10..20 yd) and the 8 yd inner edge are gone: every client uses the same fixed
-- distances below, so the leader no longer has to learn a follower's wider leash (the SETTLE rule is gone too).
--   a follower farther than FOLLOW_START (15) walks to the leader and stops FOLLOW_KEEP (4) + STOP_NEAR short of it (no inner
--   edge: it is never sent back out); farther than FAR (30) it drops its own quest business; CATCHUP_FAR (200) or more, or on
--   another map at no known distance, it takes the quickest way to the leader (party/catchup: walk / AXIOM trip / flight /
--   Hearthstone / Mage teleport), reading the leader's position at most every POS_SAMPLE (0.5) s.
--   the leader waits for a follower farther than FOLLOW_START and within LEADER_WAIT_NEAR (50) until it is within FOLLOW_START;
--   the same wait covers a follower up to CATCHUP_FAR (at one run speed a follower 50-200 yd behind never closes the gap).
-- ============================================================================

local C = {
    FOLLOW_START = 15,       -- 0.2.49: a follower farther than this from the leader walks to it; the leader's wait releases within it
    -- PP 0.3.2 (user 2026-12-15: "Edit Follower logic allow the player to have no minimum distance to the Leader"; logs
    -- 10:16-10:24: the follower trailed a walking leader at 7-9 yd and stopped 6.5 yd short of a standing one): the follow walk
    -- aims AT the leader (was 4 yd short) and is stopped within STOP_NEAR of it; behind a walking leader it starts beyond 3.5 yd (was 8): just
    -- outside AXIOM's ~3 yd arrival, so a walk that just arrived where the leader was does not restart at once (stop-and-go,
    -- tests/test_polestar_party_pursuit_0246.lua). FOLLOW_START (15) stays: a follower that stands within it of a STANDING leader
    -- does not start a walk - that is no minimum distance, the follower may stand anywhere up to the leader.
    FOLLOW_KEEP = 0,         -- 0.2.49: the follow walk aims this far short of the leader (0.3.2: at the leader)
    FOLLOW_TRAIL = 3.5,      -- 0.2.49: behind a WALKING leader a follower starts beyond this (0.3.2: 3.5, was 8)
    LEADER_MOVING = 2,       -- 0.2.49: yards per second: a leader moving at least this fast is walking
    MOTION_KEEP = 1.0,       -- 0.2.49: seconds a leader still counts as walking after its last observed motion
    FAR = 30,                -- 0.2.49: a follower farther than this drops its own business (turn-in / accept / do) and follows
    LEADER_WAIT_NEAR = 50,
    -- 0.2.71 (log 2026-12-12: "Leader waits: follower far" 70 times, each stopping the leader's walk for a follower 15-17 yd behind;
    -- user 2026-12-12): the leader starts waiting only for a follower farther than this that is not closing in, and the wait
    -- still ends within FOLLOW_START
    LEADER_WAIT_START = 30,
    CLOSING_YD = 0.5,        -- 0.2.71: yards the follower must gain per sample (1..3 s apart) to count as closing in   -- 0.2.49: the leader waits for a follower within this (and beyond FOLLOW_START) until within FOLLOW_START
    CATCHUP_FAR = 200,       -- 0.2.49: a follower this far or farther takes the quickest way to the leader (party/catchup)
    CATCHUP_RELEASE = 150,   -- 0.2.49: ... and goes back to the ordinary follow once nearer than this (no flapping on 200)
    POS_SAMPLE = 0.5,        -- 0.2.49: seconds between two reads of the leader's position on a catch-up (user: at most every 500 ms)
    STOP_NEAR = 2.5,         -- yards: a follow walk of ours is stopped within FOLLOW_KEEP + this of the leader
    LEASH_FAR = 27,          -- the fixed fallback of party/assist's scan range
    COMBAT_LEASH = 30,       -- minimum of ranges().chase: a fight / objective target farther than that from the leader is not chased
    WAIT_BUDGET = 120,       -- most seconds the leader waits for a lagging follower
    OFFLINE_HOLD = 120,      -- a member offline this long is dropped from the roster
    EMPTY_READ_GRACE = 3,    -- one empty get_party_members() read does not drop the party for this long
    MOVE_CADENCE = 0.5,      -- seconds between two follow-the-leader move requests
    MOVING_SHIFT = 5,        -- 0.2.51: yards a WALKING leader moves before a running follow walk is re-aimed
    MOVE_MIN_SHIFT = 1.5,    -- yards the leader must move before a new move request is sent
    SHARE_WINDOW = 10,       -- seconds a quest-share answer is waited for
    TURNIN_RANGE = 15,       -- minimum of ranges(L).turnin: yards from the leader to a quest's finish NPC inside which a follower
                             -- hands the quest in (NPC reach 5 yd: turnin + 5 <= far, so "far" never interrupts a hand-in)
    DO_RANGE = 30,           -- minimum (= COMBAT_LEASH): yards from the leader inside which a quest's objective targets let a
                             -- follower do its own part (ranges(L).chase)
    FOLLOW_MAP_FRESH = 10,   -- seconds a member's map position may be old and still steer a follower while the member is out of object range
    Q_SNAPSHOT_TRUST = 10,   -- seconds a Q|S snapshot's silence means "not held"; a Q|D lost after it is never seen (party/quests)
    RESULT_MAX_AGE = 300,    -- seconds a leader's push result (wire R line) counts; an older result is ignored (party/wire, party/quests)
    BUSY_MAX = 30,           -- seconds a started accept / hand-in / quest-object task keeps the follower from following
    BUSY_FAR = 60,           -- ... unless the leader is farther than this (then the follower walks back whatever it does)
    REST_WITH = 90,          -- 0.2.51: a leader below this % health or mana rests beside a resting follower
    HEALTH_LOW = 50,         -- 0.2.51: percent health at or below which the leader waits for a follower (out of combat)
    MANA_LOW = 20,           -- percent mana at or below which the leader waits for a follower to drink (out of combat)
    MFPARTY_GRACE = 30,      -- seconds without a fresh MFParty U line from any member (refreshed every 5 / 20 s) before
                             -- the leader shares by itself (party.lua sync_share)
    -- 0.2.45 (user 2026-12-10): "If a party member dies then the other party members should move to the dead party member's
    -- corpse and remain until the party member is alive. Anytime a party member is resting then move the other party members
    -- within 5 yards of the resting party member."
    GATHER_WITHIN = 5,       -- yards from a resting member / a corpse within which the others stand (no walk inside it)
    GATHER_GOAL = 3,         -- yards from it the walk aims at (inside GATHER_WITHIN, so the walk ends inside the ring)
    HELP_WITHIN = 10,        -- a fighting member with no attacker in my reach: walk until within this of it (party.urgent)
    -- 0.2.48 (user 2026-12-10): "Ensure all players hand in quests when the leader hands in quests. If the follower is within
    -- 50 yards of a quest that can be turned in, ... the follower will move to the quest turn-in position and the leader will follow"
    TURNIN_NEAR = 50,        -- a follower hands in a completed quest whose finish NPC is within this of it (party/plan "turnin")
    TURNIN_FOLLOW_BUDGET = 90, -- most seconds the leader follows / waits for a follower's hand-in (plan wait "turnin")
}

--- Every distance a client uses (0.2.49: fixed - there is no leash slider any more):
---   leash    FOLLOW_START (15): a standing follower farther than this starts a walk to the leader
---   goal     FOLLOW_KEEP (4): the follow walk aims this far short of the leader, on the follower's side
---   stop     STOP_NEAR: a walk of ours is stopped within goal + stop (6.5 yd) of the leader
---   far      FAR (30): a follower farther than this drops its own business and follows (plan "follow")
---   wait     FOLLOW_START: the leader waits for a follower farther than this ...
---   near     LEADER_WAIT_NEAR (50): ... within this (the user's rule; party/plan carries the wait on to catchup) ...
---   release  FOLLOW_START: ... until the follower is within this
---   catchup  CATCHUP_FAR (200): the follower takes the quickest way to the leader (party/catchup)
---   chase    COMBAT_LEASH + 5: a fight / objective / assist target farther than this from the leader is not chased
---   turnin   TURNIN_RANGE + 7: a finish NPC within this of the leader is handed in at
function C.ranges()
    return {
        inner = 0,
        leash = C.FOLLOW_START,
        goal = C.FOLLOW_KEEP,
        stop = C.STOP_NEAR,
        far = C.FAR,
        wait = C.FOLLOW_START,
        near = C.LEADER_WAIT_NEAR,
        release = C.FOLLOW_START,
        catchup = C.CATCHUP_FAR,
        chase = C.COMBAT_LEASH + 5,
        turnin = C.TURNIN_RANGE + 7,
    }
end

--- The leader's distances: the same fixed table.
function C.leader_ranges()
    return C.ranges()
end

return C
