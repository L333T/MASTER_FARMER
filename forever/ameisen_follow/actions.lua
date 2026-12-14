-- Product action arbitration. No queued callbacks or stored game objects.
-- Sentinel steering and emergency key releases are deliberately not routed here.
local A = {}
local frame_used, framed = {}, false
local exit_locked = false
local next_action = -1e9
function A.set_exit_lock(value) exit_locked = value == true end
-- The leave call owns both lanes, including re-entrant callbacks from native code.
function A.leave_exclusive(fn)
    if not exit_locked or not framed or frame_used.any or frame_used.control or frame_used.combat then
        return false, "deferred"
    end
    frame_used.control, frame_used.combat, frame_used.any = true, true, true
    local ok, result = pcall(fn)
    if not ok then return false, "native error" end
    return result ~= false, result
end
local next_send, last_report, last_time = {}, -1e9, -1e9
local retry, sent, blocked, attempts = {}, 0, 0, 0
local prune_at = -1e9
local function clock()
    local ok, t = pcall(core.time)
    return ok and tonumber(t) or 0
end
function A.begin_frame(report)
    framed, frame_used = true, {}
    local t = clock()
    if report ~= false and blocked > 0 and t - last_report >= 10 then
        last_report = t
        local ok, log = pcall(require, "ialog")
        if ok and type(log) == "table" and type(log.info) == "function" then
            log.info("action gate: %d attempts, %d accepted, %d deferred (no queued actions)", attempts, sent, blocked)
        end
        attempts, sent, blocked = 0, 0, 0
    end
end
function A.end_frame() framed = false end
function A.ready(kind)
    local lane = (kind == "target" or kind == "dismount" or kind == "pet") and "control" or "combat"
    local t = clock()
    if t < last_time then next_send, retry, prune_at, next_action = {}, {}, -1e9, -1e9 end
    return not exit_locked and not (framed and frame_used.any) and t >= next_action and t >= (next_send[lane] or -1e9)
end
function A.send(kind, key, fn, ...)
    if exit_locked then return false, "exiting battleground" end
    local t = clock()
    if t < last_time then next_send, retry, prune_at, next_action = {}, {}, -1e9, -1e9 end
    last_time = t
    local lane = (kind == "target" or kind == "dismount" or kind == "pet") and "control" or "combat"
    local id = tostring(kind) .. ":" .. tostring(key)
    if (framed and frame_used.any) or t < next_action or t < (next_send[lane] or -1e9) or t < (retry[id] or -1e9) then
        blocked = blocked + 1
        return false, "deferred"
    end
    -- Charge before the native call: false/throw does not allow a burst of retries.
    frame_used[lane], frame_used.any, next_send[lane], next_action = true, true, t + 0.10, t + 0.05
    retry[id] = t + 0.75
    attempts = attempts + 1
    local ok, result = pcall(fn, ...)
    if ok and result ~= false then
        sent = sent + 1
        retry[id] = t + ((lane == "control" or kind == "item" or kind == "mount") and 0.75 or 0.10)
    end
    -- Keep only recent scalar keys; never retain a unit or native function.
    if t >= prune_at then
        prune_at = t + 1
        for k, deadline in pairs(retry) do if deadline <= t then retry[k] = nil end end
    end
    return ok and result ~= false
end
return A
