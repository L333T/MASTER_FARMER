-- Mage: Polymorph one add of a dungeon pack (auto_dungeon). Self-contained decision module; main.lua
-- injects its helpers so this file makes no host call it has not been handed, except the izi spell
-- object methods (pcall) and the read-only `common/enums` tables.
--
--   local poly = require("mage_poly").new({ unit = unit, alive = alive, izi = izi,
--       controlled = fn(u), is_boss = fn(u), cast = fn(ids, target, me, now), clock = core.time })
--   local label = poly.tick(me, tank, pack, now, { enabled = bool, kill_guid = guid or nil })
--   poly.sheep_guid()   -- GUID of our active sheep, or nil
--   poly.reset()
--
-- Live stubs (scripts/.api) behind every call:
--   game_object.lua  is_valid, get_class, get_creature_type (1 Beast, 7 Humanoid, 8 Critter),
--                    is_boss, is_in_combat, get_position, get_name, get_guid, get_health,
--                    get_max_health, get_max_power(power_type), get_target, is_casting_spell,
--                    is_channelling_spell, get_debuff_data(spec) -> buff_manager_data|nil
--   common/modules/buff_manager.lua  buff_manager_data.remaining: ms left (expire - game_time)
--   common/izi_sdk.lua  game_object:get_health_percentage() (1..100),
--                    game_object:is_cc_immune(cc_flags?) -> boolean, ...,
--                    izi.spell(id), spell:is_learned(), spell:is_castable_to_unit(target, opts)
--   common/geometry/vector_3.lua  vec3:dist_to(other)
--   common/enums.lua class_id.MAGE, power_type.MANA, creature_type.*, cc_flags.INCAPACITATE
local M = {}

M.IDS = { 12826, 12825, 12824, 118 }       -- Polymorph ranks 4..1 (mage_data.lua), highest first
M.RANGE = 30                               -- yd
M.MIN_HEALTH = 30                          -- % a new sheep must be above
M.REFRESH_S = 2                            -- re-sheep when less than this is left
M.GRACE_S = 2.5                            -- after a cast is sent: time for the debuff to appear
M.MAX_MISSES = 3                           -- sends without a debuff before the add is given up

-- Documented fallbacks when common/enums cannot be read (game_object.lua get_creature_type comment,
-- main.lua's Mage class id 8, Enum.PowerType.Mana 0 linked from get_power).
local FALLBACK = { mage = 8, mana = 0, beast = 1, humanoid = 7, critter = 8 }

function M.new(deps)
    deps = deps or {}
    local unit, alive, izi = deps.unit, deps.alive, deps.izi
    local P = {}
    local sheep = nil           -- { guid, name, sent_at, seen, expire, misses }
    local banned = {}           -- guid -> true: Polymorph never landed on it this fight
    local spells = {}           -- id -> izi spell
    local reported = {}
    local consts = nil

    local function report(message)
        if reported[message] then return end
        reported[message] = true
        local fn = deps.report or (type(core) == "table" and core.log_error) or nil
        if fn then pcall(fn, "[auto_dungeon mage_poly] " .. message) end
    end

    -- pcall a method of an izi spell object; a throw is reported once and answers nil.
    local function call(obj, name, ...)
        local fn = obj and obj[name]
        if type(fn) ~= "function" then return nil end
        local ok, a, b = pcall(fn, obj, ...)
        if not ok then report("spell:" .. name .. " failed: " .. tostring(a)) return nil end
        return a, b
    end

    local function enums()
        if consts then return consts end
        local loader = deps.enums or function() return require("common/enums") end
        local ok, e = pcall(loader)
        e = ok and type(e) == "table" and e or {}
        local function field(group, key, default)
            local g = e[group]
            local v = type(g) == "table" and g[key] or nil
            if type(v) == "number" then return v end
            return default
        end
        consts = {
            mage = field("class_id", "MAGE", FALLBACK.mage),
            mana = field("power_type", "MANA", FALLBACK.mana),
            incap = field("cc_flags", "INCAPACITATE", nil),
            types = {},
        }
        consts.types[field("creature_type", "BEAST", FALLBACK.beast)] = true
        consts.types[field("creature_type", "HUMANOID", FALLBACK.humanoid)] = true
        consts.types[field("creature_type", "CRITTER", FALLBACK.critter)] = true
        return consts
    end

    local function guid(u)
        local g = unit(u, "get_guid")
        if g == nil or g == "" then return nil end
        return g
    end

    local function is_alive(u)
        return guid(u) ~= nil and alive(u) == true
    end

    local function target_guid(u)
        return guid(unit(u, "get_target"))
    end

    local function health_pct(u)
        local v = tonumber(unit(u, "get_health_percentage"))
        if v then return v end
        local cur, max = tonumber(unit(u, "get_health")), tonumber(unit(u, "get_max_health"))
        if cur and max and max > 0 then return cur / max * 100 end
        return nil
    end

    local function distance(a, b)
        local pa, pb = unit(a, "get_position"), unit(b, "get_position")
        if pa == nil or pb == nil then return nil end
        local fn = pa.dist_to
        if type(fn) ~= "function" then return nil end
        local ok, d = pcall(fn, pa, pb)
        return ok and tonumber(d) or nil
    end

    -- Seconds of Polymorph left on u (any rank), 0 when none.
    local function poly_left(u)
        local data = unit(u, "get_debuff_data", M.IDS)
        if type(data) ~= "table" or data.is_active == false then return 0 end
        local ms = tonumber(data.remaining)
        if not ms or ms <= 0 then return 0 end
        return ms / 1000
    end

    local function spell(id)
        if spells[id] == nil then
            local fn = izi and izi.spell
            local ok, s = false, nil
            if type(fn) == "function" then ok, s = pcall(fn, id) end
            spells[id] = (ok and s) or false
        end
        return spells[id] or nil
    end

    local function best_rank()
        for i = 1, #M.IDS do
            local s = spell(M.IDS[i])
            if s and call(s, "is_learned") == true then return M.IDS[i], s end
        end
        return nil
    end

    local function castable(s, u)
        local ok = call(s, "is_castable_to_unit", u, { skip_moving = true })
        return ok == true
    end

    -- Static fitness: Polymorph can take it and it is worth taking.
    local function sheepable(me, u, c)
        if not is_alive(u) or unit(u, "is_in_combat") ~= true then return false end
        if not c.types[unit(u, "get_creature_type")] then return false end
        if deps.is_boss and deps.is_boss(u) == true then return false end
        local immune
        if c.incap then immune = unit(u, "is_cc_immune", c.incap) else immune = unit(u, "is_cc_immune") end
        if immune == true then return false end
        local d = distance(me, u)
        return d ~= nil and d <= M.RANGE
    end

    local function score(u, c, tank_g)
        local caster = (tonumber(unit(u, "get_max_power", c.mana)) or 0) > 0
            or unit(u, "is_casting_spell") == true or unit(u, "is_channelling_spell") == true
        local tg = target_guid(u)
        local on_party = tg ~= nil and tg ~= tank_g and tg ~= guid(u)
        return caster and 1 or 0, on_party and 1 or 0, health_pct(u) or 0
    end

    local function better(a, b)
        if a[1] ~= b[1] then return a[1] > b[1] end
        if a[2] ~= b[2] then return a[2] > b[2] end
        return a[3] > b[3]
    end

    local function label_for(result, u)
        if result == "cast" then
            return "Polymorph on " .. tostring(unit(u, "get_name") or "an add")
        elseif result then
            return "Holding for Polymorph"
        end
        return nil
    end

    function P.reset()
        sheep, banned = nil, {}
    end

    function P.sheep_guid()
        return sheep and sheep.guid or nil
    end

    function P.tick(me, tank, pack, now, opts)
        opts = opts or {}
        if type(now) ~= "number" then
            local ok, t = false, nil
            if deps.clock then ok, t = pcall(deps.clock) end
            now = ok and tonumber(t) or 0
        end
        if opts.enabled ~= true or type(pack) ~= "table" then P.reset() return nil end
        local c = enums()
        if unit(me, "get_class") ~= c.mage or not is_alive(me) then P.reset() return nil end
        local id, s = best_rank()
        if not id then P.reset() return nil end

        -- the fight as it stands
        local live, by_guid = {}, {}
        for i = 1, #pack do
            local u = pack[i]
            local g = guid(u)
            if g and not by_guid[g] and is_alive(u) and unit(u, "is_in_combat") == true then
                live[#live + 1] = u
                by_guid[g] = u
            end
        end
        if #live == 0 then P.reset() return nil end
        local tank_g = guid(tank)
        local tank_target = tank_g and target_guid(tank) or nil
        local kill = opts.kill_guid

        -- our sheep: forget it once dead, gone from the pack or the last one left
        if sheep then
            local u = by_guid[sheep.guid]
            if not u or #live <= 1 then sheep = nil end
        end
        if #live < 2 then return nil end

        -- someone else's crowd control is up: the party has its CC
        for i = 1, #live do
            local u = live[i]
            if (not sheep or guid(u) ~= sheep.guid) and deps.controlled and deps.controlled(u) == true then
                return nil
            end
        end

        if sheep then
            local u = by_guid[sheep.guid]
            local left = poly_left(u)
            if left > 0 then
                sheep.seen, sheep.misses, sheep.expire = true, 0, now + left
                if left >= M.REFRESH_S then return nil end
            elseif now < sheep.sent_at + M.GRACE_S then
                return nil                                        -- the cast may still be landing
            end
            -- broken, fading or never landed: re-sheep unless it is tanked or now the kill target
            local tanked = (tank_g ~= nil and target_guid(u) == tank_g) or sheep.guid == tank_target
                or sheep.guid == kill
            if left <= 0 and not sheep.seen then
                sheep.misses = sheep.misses + 1
                if sheep.misses >= M.MAX_MISSES then banned[sheep.guid] = true tanked = true end
            end
            if tanked or not sheepable(me, u, c) or not castable(s, u) then
                sheep = nil
                return nil
            end
            local result = deps.cast({ id }, u, me, now)
            if result == "cast" then sheep.sent_at, sheep.seen = now, false end
            return label_for(result, u)
        end

        -- a new sheep
        local best, best_score = nil, nil
        for i = 1, #live do
            local u = live[i]
            local g = guid(u)
            if g ~= tank_target and g ~= kill and not banned[g] and sheepable(me, u, c)
                and (health_pct(u) or 0) > M.MIN_HEALTH then
                local sc = { score(u, c, tank_g) }
                if (not best or better(sc, best_score)) and castable(s, u) then best, best_score = u, sc end
            end
        end
        if not best then return nil end
        local result = deps.cast({ id }, best, me, now)
        if result == "cast" then
            sheep = { guid = guid(best), sent_at = now, seen = false, expire = nil, misses = 0 }
        end
        return label_for(result, best)
    end

    return P
end

return M
