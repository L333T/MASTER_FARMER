-- Group prompts and death (audit D2 / D5, 2026-11-28). Only while a run is on:
--
--   START_LOOT_ROLL    Need on class-appropriate gear upgrades, else Greed or Pass
--   CONFIRM_LOOT_ROLL  report a bind prompt for a roll this product sent
--   READY_CHECK        Ready while alive, Not ready while dead
--   PARTY_INVITE_REQUEST  accepted while "Accept party invites" is on (0.10.16)
--   Dungeon Finder     the "group found" popup (core.input.has_dungeon_proposal)
--                      accepted while "Accept Dungeon Finder groups" is on (0.10.16)
--   role check         accepted with this character's role (healer, else damage)
--   RESURRECT_REQUEST  accepted while dead
--   own death          the soulstone / Reincarnation offer is taken once the
--                      party has been out of combat for QUIET_S (never into
--                      the fight that killed us), retried every RETRY_S
--
-- The game-event callback only queues; everything is answered on the update
-- tick through `api` (the core.input / core.game_ui calls, injected so the
-- tests can run it).
local M = {}
local queue = {}
local QUIET_S, RETRY_S, ROLE_POLL_S, PROPOSAL_POLL_S = 3, 10, 1, 1
local state
local ROLL_RETRY_S, ITEM_WAIT_S, ROLL_DEFAULT_S = 0.25, 2, 60

local NEED, GREED, PASS = 1, 2, 0
local NAMES = { [NEED] = "Need", [GREED] = "Greed", [PASS] = "Pass" }

function M.reset()
    queue = {}
    state = { quiet_since = nil, soulstone_at = 0, role_at = 0, proposal_at = 0, rolls = {} }
end
M.reset()

--- The game-event callback (dispatch table): queue the prompts we answer.
local handlers = {
    START_LOOT_ROLL = function(args, now)
        local id = args and tonumber(args[1])
        if id and id >= 0 and id % 1 == 0 then
            queue[#queue + 1] = { kind = "roll", id = id, timer = tonumber(args[2]), started = now }
        end
    end,
    CONFIRM_LOOT_ROLL = function(args)
        if args and args[1] ~= nil then
            queue[#queue + 1] = { kind = "confirm_roll", id = tonumber(args[1]), choice = tonumber(args[2]) }
        end
    end,
    READY_CHECK = function() queue[#queue + 1] = { kind = "ready" } end,
    PARTY_INVITE_REQUEST = function(args)
        queue[#queue + 1] = { kind = "invite", from = type(args) == "table" and args[1] or nil }
    end,
    RESURRECT_REQUEST = function() queue[#queue + 1] = { kind = "resurrect" } end,
}
function M.on_event(name, args, now)
    local handler = handlers[name]
    if handler then handler(args, now) end
end

function M.pending()
    local count = #queue
    for _, roll in pairs(state.rolls) do
        if not roll.done then count = count + 1 end
    end
    return count
end

local function try_roll(api, ctx, pending, now)
    if pending.done or now < pending.next_try or now >= pending.expires then return end
    pending.next_try = now + ROLL_RETRY_S
    local info = api.roll_info(pending.id)
    local wait = now < pending.wait_until
    if type(info) ~= "table" then
        pending.done = not wait
        return
    end
    local kind = info.can_greed == true and GREED or PASS
    local why
    if ctx.need ~= false and info.can_need == true and type(api.need) == "function" then
        local need, reason = api.need(pending.id, info)
        if need == nil and wait then return end
        if need == true then kind = NEED end
        why = reason
    end
    local name = tostring(info.name or "an item")
    if api.roll(pending.id, kind) == true then
        pending.done, pending.sent, pending.name = true, kind, name
        api.log(string.format("Loot roll sent: %s on %s%s", NAMES[kind], name,
            why and (" - " .. tostring(why)) or ""))
    elseif not wait then
        pending.done = true
        api.log(string.format("Loot roll could not be sent: %s on %s", NAMES[kind], name))
    end
end

--- ctx: running, alive, dead, healer, party_fighting
function M.tick(api, ctx, now)
    if not ctx.running then
        queue, state.rolls = {}, {}
        state.quiet_since = nil
        return
    end
    if ctx.rolls == false then state.rolls = {} end
    for id, roll in pairs(state.rolls) do
        if now >= roll.expires then state.rolls[id] = nil end
    end
    local list = queue
    queue = {}
    for _, prompt in ipairs(list) do
        if prompt.kind == "roll" then
            if ctx.rolls ~= false and not state.rolls[prompt.id] then
                local started = prompt.started or now
                local seconds = prompt.timer and prompt.timer > 0 and prompt.timer / 1000 or ROLL_DEFAULT_S
                prompt.expires = started + seconds
                prompt.wait_until = math.min(started + ITEM_WAIT_S, prompt.expires - ROLL_RETRY_S)
                prompt.next_try = now
                if now < prompt.expires then
                    state.rolls[prompt.id] = prompt
                    try_roll(api, ctx, prompt, now)
                end
            end
        elseif prompt.kind == "confirm_roll" then
            local roll = state.rolls[prompt.id]
            if roll and roll.sent and roll.sent ~= PASS and roll.sent == prompt.choice and not roll.confirm_prompt then
                roll.confirm_prompt = true
                api.log(string.format("Confirm %s on %s in game to submit the bind-on-pickup roll.",
                    NAMES[roll.sent], roll.name))
            end
        elseif prompt.kind == "invite" then
            if ctx.invites == true then
                api.answer_invite(true)
                api.log("Accepted a party invite" .. (type(prompt.from) == "string" and prompt.from ~= ""
                    and (" from " .. prompt.from) or "") .. ".")
            end
        elseif prompt.kind == "ready" then
            api.ready(ctx.alive == true)
        elseif prompt.kind == "resurrect" then
            if ctx.dead then
                api.answer_resurrect(true)
                api.log("Accepted a resurrection.")
            end
        end
    end
    for _, roll in pairs(state.rolls) do try_roll(api, ctx, roll, now) end
    if ctx.proposals == true and now >= state.proposal_at then
        state.proposal_at = now + PROPOSAL_POLL_S
        -- once per popup: it stays up until the whole group has answered
        if api.has_proposal() == true then
            if not state.proposal_answered then
                state.proposal_answered = true
                api.accept_proposal(true)
                api.log("Accepted the Dungeon Finder group.")
            end
        else
            state.proposal_answered = nil
        end
    end
    if now >= state.role_at then
        state.role_at = now + ROLE_POLL_S
        if ctx.role and api.has_role_check() == true then
            local tank, healer, damage = ctx.role == 2, ctx.role == 4, ctx.role == 8
            if (tank or healer or damage) and api.accept_role(true, tank, healer, damage) == true then
                api.log("Answered the role check as " .. (tank and "tank" or healer and "healer" or "damage") .. ".")
            end
        end
    end
    if ctx.dead then
        if ctx.party_fighting then
            state.quiet_since = nil
        else
            state.quiet_since = state.quiet_since or now
            if now - state.quiet_since >= QUIET_S and now >= state.soulstone_at then
                state.soulstone_at = now + RETRY_S
                if api.use_soulstone() == true then api.log("Used the soulstone / Reincarnation offer.") end
            end
        end
    else
        state.quiet_since = nil
    end
end

return M
