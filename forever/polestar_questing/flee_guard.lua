-- ============================================================================
-- Master Farmer - Polestar Questing
-- flee_guard.lua - defensive spells and Blink while Flee When Overwhelmed runs
-- ============================================================================
-- 0.1.16 (user 2026-12-05): "Use defensive spells when the player begins to flee ... Mage: the best known armor spells
-- while running away (Mana Shield, Frost Armor or better if known and off gcd). Use Blink to gain more distance from
-- enemy targets more quickly when off gcd."
--
-- While flee.lua runs, the rotation casts nothing (flee.tick owns the tick), so this module is the only caster. Every
-- flee tick it sends at most one instant spell, through spellcheck.core_cast (learned, usable, off cooldown and off the
-- global cooldown, not casting, not stunned - the core API, as every cast of the product). Each spell is the highest rank
-- the spellbook scan found (spellbook.family). A spell unticked on the Spells tab is not used; one never touched is.
-- Mage, in this order:
--   1. Frost Nova   - an attacker within NOVA_YD that is not already rooted / stunned (combatcheck.held)
--   2. Blink        - an attacker within BLINK_NEAR yd, the player facing the run (within BLINK_DEG of the heading
--                     being walked), not swimming, and the landing point BLINK_YD ahead neither inside another mob's
--                     aggro circle nor closer to the attackers than the player is now
--   3. Ice Barrier, else Mana Shield - when no absorb of either is up
--   4. Ice Armor, else Frost Armor   - when neither is up (attackers that hit the player are slowed)
-- Other classes: the absorb / escape spells they have (Power Word: Shield; Divine Shield, else Divine Protection;
-- Sprint, Evasion; Barkskin), each when its buff is not up. A spell the game refused is not tried again for RETRY_S s.
-- ============================================================================

local G = {}

G.NOVA_YD = 9
G.BLINK_NEAR = 15          -- yd: Blink only with an attacker this close
G.BLINK_YD = 20            -- yd Blink carries the player
G.BLINK_DEG = 30           -- degrees between facing and the run heading
G.PULL_PAD = 3             -- yd added to another mob's aggro circle
G.RETRY_S = 1.0
G.GAP_S = 0.3              -- s between two casts

-- one plan per class: { name, kind, also = { buffs that make it unnecessary } }
G.PLANS = {
    MAGE = {
        { name = "Frost Nova", kind = "nova" },
        { name = "Blink", kind = "blink" },
        { name = "Ice Barrier", kind = "buff", also = { "Ice Barrier", "Mana Shield" } },
        { name = "Mana Shield", kind = "buff", also = { "Ice Barrier", "Mana Shield" } },
        { name = "Ice Armor", kind = "buff", also = { "Ice Armor", "Frost Armor" } },
        { name = "Frost Armor", kind = "buff", also = { "Ice Armor", "Frost Armor" } },
    },
    PRIEST = { { name = "Power Word: Shield", kind = "buff" } },
    PALADIN = {
        { name = "Divine Shield", kind = "buff", also = { "Divine Shield", "Divine Protection" } },
        { name = "Divine Protection", kind = "buff", also = { "Divine Shield", "Divine Protection" } },
    },
    ROGUE = { { name = "Sprint", kind = "buff" }, { name = "Evasion", kind = "buff" } },
    DRUID = { { name = "Barkskin", kind = "buff" } },
}

local tried = {}           -- name -> time of the last attempt
local last_cast = -1e9

local function safe(fn)
    local ok, v = pcall(fn)
    if ok then return v end
    return nil
end

local function mod(name)
    local m = package.loaded[name]
    if type(m) == "table" then return m end
    local ok, r = pcall(require, name)
    if ok and type(r) == "table" then return r end
    return nil
end

local function trail(fmt, ...)
    local el = mod("errorlog")
    if el and type(el.trail) == "function" then pcall(el.trail, "move", fmt, ...) end
end

local function d2(ax, ay, bx, by) return (ax - bx) ^ 2 + (ay - by) ^ 2 end

local function seg_dist(px, py, ax, ay, bx, by)
    local vx, vy = bx - ax, by - ay
    local len = vx * vx + vy * vy
    local t = 0
    if len > 0 then
        t = ((px - ax) * vx + (py - ay) * vy) / len
        if t < 0 then t = 0 elseif t > 1 then t = 1 end
    end
    return math.sqrt(d2(px, py, ax + t * vx, ay + t * vy))
end

--- The class key of G.PLANS for `player`, or nil.
function G.class_of(player)
    local cid = safe(function() return player:get_class() end)
    local enums = mod("common/enums")
    local ids = enums and enums.class_id
    if type(ids) ~= "table" or cid == nil then return nil end
    for key in pairs(G.PLANS) do
        if ids[key] == cid then return key end
    end
    return nil
end

--- May Blink go now? (pure) `here` {x,y}, `rot` the player's facing (radians), `heading` the run being walked
--- ({ angle }), `foes` / `others` as flee.lua ({x,y} / {x,y,radius}). Returns ok, why.
function G.blink_ok(here, rot, heading, foes, others)
    if type(rot) ~= "number" then return false, "facing unknown" end
    if type(heading) ~= "table" or type(heading.angle) ~= "number" then return false, "no run heading" end
    local off = math.abs(((heading.angle - rot + math.pi) % (2 * math.pi)) - math.pi)
    if off > math.rad(G.BLINK_DEG) then return false, "not facing the run" end
    local near = math.huge
    for i = 1, #foes do near = math.min(near, math.sqrt(d2(here.x, here.y, foes[i].x, foes[i].y))) end
    if near > G.BLINK_NEAR then return false, "no attacker close" end
    local lx, ly = here.x + math.cos(rot) * G.BLINK_YD, here.y + math.sin(rot) * G.BLINK_YD
    for i = 1, #(others or {}) do
        local m = others[i]
        local reach = (m.radius or 20) + G.PULL_PAD
        local now_d = math.sqrt(d2(here.x, here.y, m.x, m.y))
        if now_d > reach and seg_dist(m.x, m.y, here.x, here.y, lx, ly) <= reach then
            return false, "would land by another mob"
        end
    end
    for i = 1, #foes do
        local f = foes[i]
        if d2(lx, ly, f.x, f.y) < d2(here.x, here.y, f.x, f.y) then return false, "toward an attacker" end
    end
    return true, nil, lx, ly
end

local function ranks_of(names)
    local sb = mod("spellbook")
    local out = {}
    for i = 1, #(names or {}) do
        local fam = sb and type(sb.family) == "function" and sb.family(names[i]) or nil
        if type(fam) == "table" then
            for _, id in ipairs(fam.ranks or { fam.id }) do out[#out + 1] = id end
        end
    end
    return out
end

local function buff_up(player, names)
    local ids = ranks_of(names)
    if #ids == 0 then return false end
    local au = mod("auras")
    return au ~= nil and type(au.buff_up) == "function" and safe(function() return au.buff_up(player, ids) end) == true
end

local function enabled(name)
    local sm = mod("smart")
    if sm and type(sm.is_enabled) == "function" then return sm.is_enabled(name, true) ~= false end
    return true
end

--- One flee tick: at most one spell. `run` is flee.lua's run ({ heading }), `here` the player's position, `foes` the
--- attackers and `others` the other mobs ({x, y, radius}). True when a spell went out.
function G.tick(player, run, here, foes, others, now)
    if not player or type(here) ~= "table" then return false end
    now = tonumber(now) or 0
    if now - last_cast < G.GAP_S then return false end
    local plan = G.PLANS[G.class_of(player) or ""]
    if not plan then return false end
    local sc, sb = mod("spellcheck"), mod("spellbook")
    if not sc or type(sc.core_cast) ~= "function" or not sb or type(sb.family) ~= "function" then return false end
    for i = 1, #plan do
        local p = plan[i]
        local fam = sb.family(p.name)
        if type(fam) == "table" and type(fam.id) == "number" and enabled(p.name) and now - (tried[p.name] or -1e9) >= G.RETRY_S then
            local go, why = false, nil
            if p.kind == "nova" then
                local ck = mod("combatcheck")
                for k = 1, #foes do
                    local f = foes[k]
                    if d2(here.x, here.y, f.x, f.y) <= G.NOVA_YD * G.NOVA_YD
                        and not (ck and type(ck.held) == "function" and f.unit and ck.held(f.unit) == true) then
                        go, why = true, "an attacker in reach"
                        break
                    end
                end
            elseif p.kind == "blink" then
                local swim = safe(function() return core.character.is_swimming() end) == true
                if not swim then
                    local rot = safe(function() return player:get_rotation() end)
                    go = G.blink_ok(here, rot, run and run.heading, foes, others)
                    why = "gaining distance"
                    -- 0.1.46: no Blink off a cliff, up a slope or into a wall (escape.lua's AXIOM survey); unknown = allowed
                    if go then
                        local okE, esc = pcall(require, "escape")
                        if okE and type(esc) == "table" and type(esc.blink_line_ok) == "function"
                            and esc.blink_line_ok(here, rot, now) == false then
                            go, why = false, "unsafe landing"
                        end
                    end
                end
            else
                go = not buff_up(player, p.also or { p.name })
                why = "not up"
            end
            if go then
                tried[p.name] = now
                local ok = sc.core_cast(fam.id, player) == true
                if ok then
                    last_cast = now
                    trail("flee: %s (%s)", p.name, tostring(why))
                    return true
                end
            end
        end
    end
    return false
end

function G.reset()
    tried, last_cast = {}, -1e9
end

return G
