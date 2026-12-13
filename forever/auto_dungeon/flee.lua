-- Flee to the dungeon entrance (0.28.0, user: "Use all available defensive spells when running to dungeon
-- entrance. Mage example: Keeping Ice armor buff Aura on player, Keeping Mana Shield buff Aura on player,
-- using Blink to escape enemy's attacking player or other useful spells and logic. Never fight back keep
-- player fleeing towards dungeon entrance position.").
--
-- Pure decisions, no host call: main.lua passes what it reads and sends the one spell this returns.
-- The walk itself stays with AXIOM; this module never stops it and never attacks. A class row is
--   { family = base spell id (resolved to the highest learned rank by api.best),
--     when = "upkeep" | "attacked" | "close" | "hp",
--     hp = health fraction at or below which an "hp" row fires, near = yards for "close" rows,
--     blink = true: needs the character to face the goal (a Blink goes forward),
--     mana = least mana fraction, group = rows of one group are alternatives (the first learned wins) }
-- Every id is a TBC family id that data/tbc_spells lists for the class; a spell the character has not
-- learned is skipped, so a Forever character simply uses what it has.
local M = {}

M.GAP = 1.2              -- s before the same spell is asked for again
M.CLOSE = 9              -- yd: an attacker this near is "close"
M.FACE = math.rad(60)    -- a Blink needs the character within this angle of the goal

M.RULES = {
    -- Mage: armor aura and Mana Shield always up, Ice Barrier when hit, Frost Nova then Blink when caught,
    -- Ice Block at the end
    [8] = {
        { key = "ice_armor", family = 7302, when = "upkeep", group = "armor" },
        { key = "mage_armor", family = 6117, when = "upkeep", group = "armor" },
        { key = "frost_armor", family = 168, when = "upkeep", group = "armor" },
        { key = "mana_shield", family = 1463, when = "upkeep", mana = 0.25 },
        { key = "ice_barrier", family = 11426, when = "attacked" },
        { key = "frost_nova", family = 122, when = "close", near = 8 },
        { key = "blink", family = 1953, when = "close", near = 9, blink = true },
        { key = "ice_block", family = 11958, when = "hp", hp = 0.15 },
    },
    [1] = {
        { key = "last_stand", family = 12975, when = "hp", hp = 0.35 },
        { key = "shield_wall", family = 871, when = "hp", hp = 0.35 },
    },
    [2] = {
        { key = "blessing_of_protection", family = 1022, when = "hp", hp = 0.35 },
        { key = "divine_shield", family = 642, when = "hp", hp = 0.2 },
    },
    [3] = {
        { key = "aspect_of_the_cheetah", family = 5118, when = "upkeep", calm = true },
        { key = "deterrence", family = 19263, when = "hp", hp = 0.35 },
    },
    [4] = {
        { key = "sprint", family = 2983, when = "attacked" },
        { key = "evasion", family = 5277, when = "hp", hp = 0.5 },
        { key = "cloak_of_shadows", family = 31224, when = "hp", hp = 0.35 },
        { key = "vanish", family = 1856, when = "hp", hp = 0.25 },
    },
    [5] = {
        { key = "power_word_shield", family = 17, when = "attacked" },
        { key = "psychic_scream", family = 8122, when = "close", near = 8, hp = 0.7 },
        { key = "desperate_prayer", family = 13908, when = "hp", hp = 0.35 },
    },
    [9] = {
        { key = "demon_armor", family = 706, when = "upkeep" },
        { key = "death_coil", family = 6789, when = "close", near = 12, hp = 0.6 },
        { key = "howl_of_terror", family = 5484, when = "close", near = 8, crowd = 2 },
    },
    [11] = {
        { key = "barkskin", family = 22812, when = "hp", hp = 0.5 },
    },
}

--- api: best(family) -> highest learned rank id or nil; buffed(family) -> true when an aura of that family
--- is up on the character; ready(id) -> true when the spell can be cast now; cast(id) -> true when it was sent.
function M.new(api)
    local F = {}
    local last = {}

    --- ctx = { class, now, hp (0-1), mana (0-1), in_combat, mounted, attackers (count), nearest (yd or nil),
    --- facing (radians off the goal or nil) }. Returns the rule key that was cast, or nil.
    function F.tick(ctx)
        local rows = M.RULES[ctx.class]
        if not rows then return nil end
        local now = ctx.now
        local attackers = ctx.attackers or 0
        local armor_done = false
        for _, row in ipairs(rows) do
            local fire = false
            if row.when == "upkeep" then
                if row.calm and (ctx.in_combat or ctx.mounted) then fire = false
                elseif row.group then
                    -- alternatives: the first learned of the group is the one kept up
                    if not armor_done and api.best(row.family) then
                        armor_done = true
                        fire = not api.buffed(row.family)
                    end
                else
                    fire = not api.buffed(row.family)
                end
                if fire and row.mana and (ctx.mana or 1) < row.mana then fire = false end
            elseif row.when == "attacked" then
                fire = attackers > 0 and not api.buffed(row.family)
            elseif row.when == "close" then
                fire = ctx.nearest ~= nil and ctx.nearest <= (row.near or M.CLOSE)
                    and (not row.hp or (ctx.hp or 1) <= row.hp)
                    and attackers >= (row.crowd or 1)
                if fire and row.blink then
                    fire = type(ctx.facing) == "number" and math.abs(ctx.facing) <= M.FACE
                end
            elseif row.when == "hp" then
                fire = ctx.in_combat == true and attackers > 0 and (ctx.hp or 1) <= (row.hp or 0)
            end
            if fire then
                local id = api.best(row.family)
                if id and not (last[row.key] and now - last[row.key] < M.GAP) and api.ready(id) then
                    last[row.key] = now
                    if api.cast(id) then return row.key end
                end
            end
        end
        return nil
    end

    function F.reset() last = {} end
    return F
end

return M
