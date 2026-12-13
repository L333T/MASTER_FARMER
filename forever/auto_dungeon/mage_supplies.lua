-- Mage supplies (0.30.0, user: "Always Conjure the highest rank Food, Water and Mana gem").
-- Pure decisions: main.lua reads the bags and the spellbook and sends the one conjure this returns.
-- Spell ids are the Conjure ranks of mage_data (lowest to highest), item ids are what each rank makes
-- (mage_data.items, best first). Only the highest rank the character has learned is ever conjured; the
-- lower ranks are never used for conjuring, even when stock of them is held.
local M = {}

M.FOOD_STOCK = 10         -- conjure food again below this many of the best item
M.WATER_STOCK = 10
M.MANA_MIN = 0.3          -- least mana fraction to start a food / water conjure
M.TOPUP_MANA = 0.9        -- least mana fraction to top up a stack that still has items
M.GAP = 3                -- s between two conjure requests

-- best first: { item = item id, spell = spell id }
M.TIERS = {
    gem = {
        { item = 8008, spell = 10054 }, { item = 8007, spell = 10053 },
        { item = 5513, spell = 3552 }, { item = 5514, spell = 759 },
    },
    water = {
        { item = 8079, spell = 10140 }, { item = 8078, spell = 10139 }, { item = 8077, spell = 10138 },
        { item = 3772, spell = 6127 }, { item = 2136, spell = 5506 }, { item = 2288, spell = 5505 },
        { item = 5350, spell = 5504 },
    },
    food = {
        { item = 22895, spell = 28612 }, { item = 8076, spell = 10145 }, { item = 8075, spell = 10144 },
        { item = 1487, spell = 6129 }, { item = 1114, spell = 990 }, { item = 1113, spell = 597 },
        { item = 5349, spell = 587 },
    },
}

--- The highest tier of `kind` whose spell the character has learned: tier, index. api.learned(spell_id).
function M.top(kind, api)
    for i, tier in ipairs(M.TIERS[kind] or {}) do
        if api.learned(tier.spell) then return tier, i end
    end
end

--- The best mana gem held: its item id, or nil. api.count(item_id).
function M.held_gem(api)
    for _, tier in ipairs(M.TIERS.gem) do
        local n = api.count(tier.item)
        if type(n) == "number" and n > 0 then return tier.item end
    end
end

--- ctx = { now, mana (0-1), free_slots, no_gem (the engine conjures gems itself), busy (moving, casting, mounted, in combat, eating or drinking) }.
--- Returns "gem" | "water" | "food" and the spell id to cast, or nil. Gems first, then water, then food.
function M.plan(api, ctx)
    if ctx.busy then return nil end
    for _, kind in ipairs({ "gem", "water", "food" }) do
        local tier = (kind ~= "gem" or not ctx.no_gem) and M.top(kind, api) or nil
        if tier then
            local n = api.count(tier.item)
            if type(n) == "number" then
                local stock = kind == "gem" and 1 or (kind == "water" and M.WATER_STOCK or M.FOOD_STOCK)
                local room = n > 0 or (type(ctx.free_slots) == "number" and ctx.free_slots > 0)
                -- 0.40.0 (log: Drinking, then Conjuring water, over and over): a restock never breaks a
                -- drink. With some of the item left it waits until mana is back; only an empty stack
                -- (nothing to drink) conjures at once.
                local floor = n > 0 and M.TOPUP_MANA or M.MANA_MIN
                local mana_ok = kind == "gem" or (ctx.mana or 1) >= floor
                if n < stock and room and mana_ok then return kind, tier.spell end
            end
        end
    end
end

return M
