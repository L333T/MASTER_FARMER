-- wow_chat_router.lua
-- Reply suggestion/classification only. Integrate with a permitted chat UI manually.
local Data = require("wow_chat_data")
local Router = {}

local function normalize(text)
    text = tostring(text or ""):lower()
    text = text:gsub("[%c]", " ")
    text = text:gsub("[%p]", " ")
    text = text:gsub("%s+", " ")
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    return text
end

local function contains_phrase(text, phrase)
    -- Phrase boundary matching prevents "hi" matching inside "this".
    -- Plain find: the phrase must not be pattern-escaped.
    return (" " .. text .. " "):find(" " .. phrase .. " ", 1, true) ~= nil
end

local function choose(list, seed)
    if not list or #list == 0 then return nil end
    -- Deterministic selection; replace with your own random source if desired.
    return list[((seed or 1) % #list) + 1]
end

local function find_category(text)
    local exact = Data.exact[text]
    if exact then return exact, 100 end

    local phrase = Data.phrase_keywords[text]
    if phrase then return phrase, 95 end

    for _, rule in ipairs(Data.patterns) do
        if text:match(rule.pattern) then
            return rule.category, 90
        end
    end

    -- Fixed priority prevents broad words such as "group" from overriding
    -- explicit cheating/botting discussion.
    local priority = {
        "botting_cheating", "party", "quest", "dungeon", "trade",
        "help", "gameplay", "compliment", "greeting", "goodbye", "ambiguous"
    }
    for _, category in ipairs(priority) do
        local phrases = (Data.extended_phrases or {})[category] or {}
        for _, phrase in ipairs(phrases) do
            if contains_phrase(text, normalize(phrase)) then
                return category, 85
            end
        end
    end

    local best_category, best_score = nil, 0
    for category, record in pairs(Data.categories) do
        local score = 0
        for _, phrase in ipairs(record.keywords or {}) do
            local normalized_phrase = normalize(phrase)
            if normalized_phrase ~= "" and contains_phrase(text, normalized_phrase) then
                score = score + math.max(1, #normalized_phrase)
            end
        end
        for _, phrase in ipairs(record.questions or {}) do
            local normalized_phrase = normalize(phrase)
            if normalized_phrase ~= "" and text == normalized_phrase then
                score = score + 50
            end
        end
        if score > best_score then
            best_category, best_score = category, score
        end
    end
    if best_category then return best_category, best_score end
    return "ambiguous", 1
end

function Router.classify(message)
    local normalized = normalize(message)
    local category, score = find_category(normalized)
    return {
        original = tostring(message or ""),
        normalized = normalized,
        category = category,
        score = score
    }
end

function Router.suggest(message, seed)
    local result = Router.classify(message)
    local record = Data.categories[result.category] or Data.categories.ambiguous
    result.reply = choose(record.replies, seed)
    result.followup = choose(record.followups, (seed or 1) + 1)
    return result
end

function Router.suggest_followup(category, seed)
    local record = Data.categories[category]
    if not record then return nil end
    return choose(record.followups, seed)
end

function Router.get_data()
    return Data
end

return Router
