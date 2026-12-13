local izi = require("common/izi_sdk")
local casting = require("spell_cast")
local nav = require("navigation")
local M = {}
local retry, pending, reported = {}, nil, {}
local function safe(fn, ...)
    if type(fn) ~= "function" then return end
    local ok, value = pcall(fn, ...)
    if ok then return value end
    if not reported[value] then
        reported[value] = true
        if core.log_error then core.log_error("[Auto Dungeon travel] " .. tostring(value)) end
    end
end
local function unit(me, method, ...)
    if me and safe(me.is_valid,me) == true then return safe(me[method],me,...) end
end
local spells = {[7]={1238640,2645}, [11]={783,1850}, [3]={5118}, [4]={2983}}
function M.reset() retry, pending = {}, nil end

-- True holds route submission until movement/casting has settled. Instant
-- mobile speed spells leave a running walk alone.
-- 0.6.6 `walking`: an AXIOM walk or trip of ours is under way. It is never stopped here
-- (AXIOM docs: "During transport waits ... do not mount or override movement"; the AXIOM
-- log 2026-11-28 09:27 showed a dock wait for the Menethil ship stopped and restarted).
-- Only instant mobile spells are cast; mounting waits for AXIOM's mount_here cue.
function M.tick(me, now, remaining, walking)
    if unit(me,"is_in_combat") == true or unit(me,"is_on_taxi") == true
        or unit(me,"is_dead_or_ghost") == true or remaining <= 8 then return false end
    if unit(me,"is_casting_spell") == true or unit(me,"is_channelling_spell") == true then
        if walking then return false end
        nav.release()
        return true
    end
    if pending and now < pending then return true end
    pending = nil
    if unit(me,"is_mounted") == true then return false end
    local class = unit(me,"get_class")
    local choices = spells[class] or {}
    for _, id in ipairs(choices) do
        if unit(me,"buff_up",id) == true then return false end
    end
    local function speed_spell()
        for _, id in ipairs(choices) do
            if now >= (retry[id] or 0) then
                local spell = safe(izi.spell,id)
                if spell and safe(spell.is_learned,spell) == true
                    and safe(spell.is_castable_to_unit,spell,me,{skip_moving=true,skip_facing=true}) == true
                    and casting.target_ready(me, me, id) then
                    local mobile = safe(spell.is_usable_while_moving,spell) == true
                    if not mobile and walking then return false end
                    if not mobile and (not nav.release() or unit(me,"is_moving") ~= false) then return true end
                    if casting.target(spell, id, me, "Auto Dungeon travel") then
                        retry[id] = now + 10
                        if not mobile then pending = now + 1 end
                        return not mobile
                    end
                end
            end
        end
    end
    -- Prefer the user's Forever Ghost Wolf before attempting a mount.
    if class == 7 then
        local acted = speed_spell()
        if acted ~= nil then return acted end
    end
    if not walking and unit(me,"is_outdoors") == true and now >= (retry.mount or 0) then
        local book = core.spell_book or {}
        for index = 1, safe(book.get_mount_count) or 0 do
            local mount = safe(book.get_mount_info,index)
            if mount and mount.is_usable == true then
                if not nav.release() or unit(me,"is_moving") ~= false then return true end
                retry.mount, pending = now + 15, now + 3
                safe(core.input and core.input.mount,index)
                return true
            end
        end
    end
    if class ~= 7 then return speed_spell() == true end
    return false
end

--- The player has a mount to ride (AXIOM walk option mount = true).
function M.can_mount(me)
    if unit(me,"is_mounted") == true then return true end
    local book = core.spell_book or {}
    for index = 1, safe(book.get_mount_count) or 0 do
        local mount = safe(book.get_mount_info,index)
        if mount and mount.is_usable == true then return true end
    end
    return false
end

--- AXIOM's mount_here cue: the walk waits on foot where riding can start. Mount without
--- stopping it (the walk rides on by itself). A class speed form already up is kept.
function M.mount_now(me, now)
    if not me or unit(me,"is_mounted") == true or unit(me,"is_in_combat") == true then return false end
    for _, id in ipairs(spells[unit(me,"get_class")] or {}) do
        if unit(me,"buff_up",id) == true then return false end
    end
    if now < (retry.mount_cue or 0) then return false end
    local book = core.spell_book or {}
    for index = 1, safe(book.get_mount_count) or 0 do
        local mount = safe(book.get_mount_info,index)
        if mount and mount.is_usable == true then
            retry.mount_cue = now + 3
            safe(core.input and core.input.mount,index)
            return true
        end
    end
    return false
end
nav.on_mount_here = function() return M.mount_now(safe(izi.me), safe(core.time) or 0) end

-- Flight-master interaction needs caster form and an unmounted player.
function M.interact_ready(me, now)
    if not nav.release() or unit(me,"is_moving") ~= false then return false end
    if unit(me,"is_mounted") == true then
        if now >= (retry.dismount or 0) then
            retry.dismount = now + 1
            safe(core.input and core.input.dismount)
        end
        return false
    end
    for _,id in ipairs(spells[unit(me,"get_class")] or {}) do
        if (id==1238640 or id==2645 or id==783) and unit(me,"buff_up",id) == true then
            if now >= (retry.form or 0) then
                retry.form = now + 1
                safe(core.input and core.input.cancel_shapeshift_form)
            end
            return false
        end
    end
    pending = nil
    return true
end
return M
