-- ============================================================================
-- Auto BG - draw.lua
-- World drawing: a red ring on the enemy target, a blue ring on the ally being
-- followed, the navigation path, and a banner with the state.
-- ============================================================================
-- render callback only, and it reads NO game object: positions and the banner
-- text are cached on the update tick (draw.cache). The path comes from the
-- navigation client's get_current_path (vec3 or {x,y,z} tables).
-- ============================================================================

---@type color
local color = require("common/color")
---@type vec2
local vec2 = require("common/geometry/vector_2")
---@type vec3
local vec3 = require("common/geometry/vector_3")
---@type plugin_helper
local plugin_helper = require("common/utility/plugin_helper")

local follow = require("follow")
local S = require("axiom")

local draw = {}

local RED    = color.new(230, 80, 70, 230)
local RING   = color.new(80, 170, 255, 230)
local PATH   = color.new(80, 170, 255, 160)
local YELLOW = color.new(240, 210, 70, 255)
local BORDER = color.new(0, 0, 0, 200)

local cached = { on = false, target = nil, ally = nil, text = "", col = YELLOW }

local function v3(p)
    if type(p) ~= "table" and type(p) ~= "userdata" then return nil end
    local ok, x, y, z = pcall(function() return p.x, p.y, p.z end)
    if not ok or type(x) ~= "number" then return nil end
    return vec3.new(x, y, z)
end

--- Update tick: what the next frames draw.
function draw.cache(on, target_pos, ally_pos, text)
    cached.on, cached.target, cached.ally, cached.text = on, target_pos, ally_pos, text or ""
end

function draw.render()
    if not cached.on then return end
    local tp, ap = v3(cached.target), v3(cached.ally)
    if tp then pcall(function() core.graphics.circle_3d(tp, 1.2, RED, 2.5, 2.0) end) end
    if ap then pcall(function() core.graphics.circle_3d(ap, 1.0, RING, 2.0, 2.0) end) end
    local c = follow.nav()
    if c then
        local path = S.current_path(c)                 -- 2.22.0: Sentinel's path, through the adapter
        if type(path) == "table" then
            local prev = nil
            for i = 1, #path do
                local pt = v3(path[i])
                if pt then
                    if prev then pcall(function() core.graphics.line_3d(prev, pt, PATH, 1.5) end) end
                    prev = pt
                end
            end
        end
    end
    local text = cached.text
    if text == "" then return end
    local ok_s, scr = pcall(function() return core.graphics.get_screen_size() end)
    if ok_s and scr then
        local ok_w, tw = pcall(function() return core.graphics.get_text_width(text, 9, 3) end)
        tw = (ok_w and type(tw) == "number") and tw or 100
        pcall(function()
            plugin_helper:draw_text_message(text, YELLOW, BORDER, vec2.new(scr.x * 0.5 - tw, scr.y * 0.25),
                vec2.new(200, 36), false, true, "auto_bg_banner", nil, true, 3)
        end)
    end
end

return draw
