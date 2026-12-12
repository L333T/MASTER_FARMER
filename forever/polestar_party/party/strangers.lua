-- ============================================================================
-- Master Farmer - Polestar Party
-- strangers: decline group invites from players outside the party (required as "party/strangers")
-- ============================================================================
-- Phase 3 (D11, user 2026-12-12: "Ignore and decline"). PARTY_INVITE_REQUEST args[1] = the inviter's name. The event callback
-- only queues; tick answers with core.input.answer_group_invite(false) (input.jsonl:9, core.lua.txt:4962: DeclineGroup, the
-- popup's Decline button; true = the call was reached) while Party mode runs and "Decline invites from outside the party" is on.
-- An invite from a current party member, or from the Party tab's Leader name, is left to the player (no answer).
-- (Polestar Group Finder's whispers get no auto reply: auto_reply.group_finder.)
-- ============================================================================

local wire = require("party/wire")

local M = {}
M.MAX_AGE = 60          -- an invite older than this is not answered (the popup times out by itself)

local pending = nil
local said = {}

function M.reset() pending, said = nil, {} end

--- PARTY_INVITE_REQUEST (event callback: queue only).
function M.on_invite(args, now)
    local name = type(args) == "table" and args[1] or nil
    if type(name) ~= "string" or name == "" then return false end
    pending = { name = name, at = type(now) == "number" and now or nil }
    return true
end

--- ctx = { now, members, leader_name }; returns true when it declined.
function M.tick(ctx)
    if not pending or type(ctx) ~= "table" then return false end
    local p = pending
    p.at = p.at or ctx.now
    pending = nil
    if type(ctx.now) == "number" and ctx.now - p.at > M.MAX_AGE then return false end
    local okO, opts = pcall(require, "party/opts")
    if okO and type(opts) == "table" and opts.on("decline") == false then return false end
    local key = wire.key(p.name)
    for _, m in ipairs(type(ctx.members) == "table" and ctx.members or {}) do
        if type(m) == "table" and (m.key == key or (type(m.name) == "string" and m.name:lower() == p.name:lower())) then return false end
    end
    local want = type(ctx.leader_name) == "string" and ctx.leader_name or ""
    if want ~= "" and (wire.key(want):lower() == key:lower() or (want:match("^([^%-]+)") or want):lower() == (p.name:match("^([^%-]+)") or p.name):lower()) then
        return false
    end
    local input = type(core) == "table" and core.input or nil
    if type(input) ~= "table" or type(input.answer_group_invite) ~= "function" then return false end
    local ok, v = pcall(input.answer_group_invite, false)
    if not said[key] then
        said[key] = true
        local el = package.loaded["errorlog"]
        if type(el) == "table" and type(el.trail) == "function" then
            pcall(el.trail, "party", "declined a group invite from %s (not in the party)", tostring(p.name))
        end
    end
    return ok and v == true
end

return M
