-- Ordered deployment with native confirmation, movement and castability owned by the caller.
--
-- ONCE PER COMBAT (2026-11-27, user: "totems should only be cast once at the
-- start of combat"): each totem in the order is dropped once when a fight
-- starts and not again until the next fight (begin_fight). A totem of ours
-- still standing in range from the last fight counts as dropped. Only a cast
-- the client never confirmed (no totem of that name 3 s later) is retried, once.
local M = {}
function M.new() return {slots={}, done={}, retry={}} end

--- A new fight: every totem in the order may be dropped once again.
function M.begin_fight(state)
    state.done, state.retry = {}, {}
end

--- The client's totem info names carry the rank ("Searing Totem V"), the
--- spell book's do not ("Searing Totem"). An exact comparison never saw a
--- placed totem as present, so the whole order was recast every 1.5 s.
function M.same_totem(info_name, name)
    if type(info_name) ~= "string" or type(name) ~= "string" or name == "" then return false end
    if info_name == name then return true end
    local rank = info_name:sub(1, #name + 1) == name .. " " and info_name:sub(#name + 2) or nil
    return rank ~= nil and (rank:match("^[IVXL]+$") ~= nil or rank:match("^%d+$") ~= nil)
end

local CONFIRM_HOLD, CONFIRM_MAX = 1.5, 3

function M.tick(state, order, entries, origin, now, api)
    state.done, state.retry = state.done or {}, state.retry or {}
    for _, id in ipairs(order) do
        local row = entries[id]
        if row and row.slot then
            local info = api.info(row.slot)
            local up = type(info) == "table" and info.have_totem == true and M.same_totem(info.totem_name, row.name)
            local mine = state.done[id]
            if mine and not mine.confirmed then
                if up then
                    mine.confirmed = true
                elseif now < mine.t + CONFIRM_HOLD then
                    -- Native state may lag a successful cast; keep the order meanwhile.
                    return true
                elseif now >= mine.t + CONFIRM_MAX then
                    if state.retry[id] then mine.confirmed = true       -- given up for this fight
                    else state.retry[id], state.done[id], mine = true, nil, nil end
                end
            end
            if not mine and type(info) == "table" then
                local old = state.slots[row.slot]
                local nearby = old and old.id == id and
                    (origin.x-old.x)^2 + (origin.y-old.y)^2 + (origin.z-old.z)^2 <= 20^2
                if up and nearby and (info.remaining == nil or info.remaining > 2) then
                    -- still standing here from the last fight: nothing to drop
                    state.done[id] = {t=now, confirmed=true}
                else
                    -- A GCD waits without allowing a damage/heal spell to overtake this order.
                    if api.gcd() > 0 then return true end
                    local result = api.cast(id)
                    if result == "cast" then
                        state.slots[row.slot] = {id=id, x=origin.x, y=origin.y, z=origin.z}
                        state.done[id] = {t=now}
                        return true
                    elseif result == "holding" then return true end
                    -- Cooldown, no mana/reagent, or an unsafe cast: continue without deadlocking healing.
                end
            end
        end
    end
    return false
end
return M
