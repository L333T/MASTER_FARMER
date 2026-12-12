-- Local terrain observations only. AXIOM remains the movement owner.
local R = require("movement/core")
local T = {}
local cache, count, window, used, world = {}, 0, -1e9, 0, nil
local function finite(v) return type(v)=="number" and v==v and math.abs(v)<20000 end
function T.reset() cache,count,window,used,world={},0,-1e9,0,nil end
function T.height(x,y,extra)
    if not finite(x) or not finite(y) or not R.ray_ok() then return nil end
    extra=extra==nil and 4 or extra
    if not finite(extra) then return nil end
    extra=math.max(-40,math.min(80,extra))
    local me=R.me()
    local ok,p=pcall(function()
        if not me or not me:is_valid() then return nil end
        return me:get_position()
    end)
    if not ok or not p or not finite(p.x) or not finite(p.y) or not finite(p.z) then return nil end
    if (x-p.x)^2+(y-p.y)^2>60^2 then return nil end
    local mok,map=pcall(core.get_map_id)
    local iok,instance=pcall(core.get_instance_id)
    if not mok or not iok or map==nil or instance==nil then return nil end
    local context=tostring(map)..":"..tostring(instance)
    if context~=world then T.reset(); world=context end
    local now=R.now()
    if now<window then T.reset(); world=context end
    -- Ray origin is part of identity: the same XY can resolve another floor.
    local key=string.format("%d:%d:%d:%.2f",math.floor(x/2),math.floor(y/2),math.floor(p.z),extra)
    local e=cache[key]
    local ttl=((x-p.x)^2+(y-p.y)^2<=4) and 0.25 or 2
    if e and now>=e.t and now-e.t<ttl and math.abs(p.z-e.pz)<0.5 then return e.z end
    if now-window>=1 then window,used=now,0 end
    if used>=6 then return nil end -- expired values never bypass the budget
    local found,h=pcall(require,"common/utility/coords_helper")
    if not found or type(h)~="table" or type(h.get_terrain_height)~="function" then return nil end
    used=used+1
    local good,z=pcall(h.get_terrain_height,h,x,y,extra)
    if not good then R.ray_error("terrain height"); return nil end
    if not finite(z) or (z==0 and math.abs(p.z)>=8) then return nil end
    if count>=64 then cache,count={},0 end
    if not cache[key] then count=count+1 end
    cache[key]={z=z,t=now,pz=p.z}
    return z
end
-- Preserve the caller's floor hint unless a nearby observation corroborates it.
function T.ground_z(x,y,hint)
    local z=T.height(x,y,4)
    if z and (not finite(hint) or math.abs(z-hint)<=8) then return z end
    return finite(hint) and hint or nil
end
return T
