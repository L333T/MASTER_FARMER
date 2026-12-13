-- The Forever LFGDungeons.db2 record IDs are independent of travel map IDs.
-- Some wings share one Finder entry. The published names below come from the
-- enUS client table (layout 34B02DE8), restricted to dungeon destinations.
--
-- There is no queue-status call, so a join is sent ONCE and then latched; it is sent again only
-- after an instance was entered and left, or after the settings changed or the option was
-- switched off and on. (A repeated select_dungeon may toggle a selection; never spammed.)
local M = {}
M.DELAY_S, M.FIRST_DELAY_S, M.FULL_PARTY = 20, 5, 4
M.dungeons = {
    {3269, "Alcaz Prison"}, {9, "Blackfathom Deeps"}, {3268, "Blackmaw Hold"},
    {29, "Blackrock Depths"}, {3271, "City of Dalaran"}, {5, "Deadmines"},
    {33, "Dire Maul - East"}, {37, "Dire Maul - North"}, {35, "Dire Maul - West"},
    {3274, "Excavation Site: Wetlands"}, {13, "Gnomeregan"}, {3273, "Hall of Thanes"},
    {3275, "Krol'dok Stronghold"}, {31, "Lower Blackrock Spire"}, {25, "Maraudon"},
    {3, "Ragefire Chasm"}, {19, "Razorfen Downs"}, {15, "Razorfen Kraul"},
    {3272, "Ruins of Lordaeron"}, {17, "Scarlet Monastery"}, {2, "Scholomance"},
    {7, "Shadowfang Keep"}, {11, "Stormwind Stockades"}, {39, "Stratholme"},
    {27, "Sunken Temple"}, {3270, "The Drowned City"}, {3267, "The Shaper's Terrace"},
    {21, "Uldaman"}, {43, "Upper Blackrock Spire"}, {1, "Wailing Caverns"}, {23, "Zul'Farak"},
}
M.CATEGORY = 1  -- LE_LFG_CATEGORY_LFD
M.role_names = { [2] = "Tank", [4] = "Healer", [8] = "Damage" }
-- Forever may return a class-wide spec ID. TalentTab.db2 orders the three
-- trees per class. A tied hybrid tree cannot establish a single role.
local tree_roles = { [1]={8,8,2}, [2]={4,2,8}, [5]={4,4,8}, [7]={8,8,4}, [11]={8,8,4} }
local spec_roles = {
    [1]={[71]=8,[72]=8,[73]=2}, [2]={[65]=4,[66]=2,[70]=8},
    [5]={[256]=4,[257]=4,[258]=8}, [7]={[262]=8,[263]=8,[264]=4},
    [11]={[102]=8,[103]=8,[104]=2,[105]=4},
}
function M.role(class, spec, points, bear)
    if class == 3 or class == 4 or class == 8 or class == 9 then return 8 end
    local specs = spec_roles[class]
    if not specs then return nil end
    if specs[spec] then return class == 11 and spec == 103 and bear and 2 or specs[spec] end
    local most, result = 0, nil
    for tree, flag in ipairs(tree_roles[class]) do
        local n = points(tree)
        if type(n) ~= "number" then return nil end
        if class == 11 and tree == 2 and bear then flag = 2 end
        if n > most then most, result = n, flag
        elseif n == most and result ~= flag then result = nil end
    end
    return result
end

--- "12, 34 56" -> { 12, 34, 56 }; only whole numbers 0..1e7 count.
function M.parse_ids(text)
    local list, seen = {}, {}
    for token in tostring(text or ""):gmatch("%d+") do
        local n = tonumber(token)
        if n and n <= 1e7 and not seen[n] then seen[n] = true list[#list + 1] = n end
    end
    return list
end

--- One whole number, or nil.
function M.parse_number(text)
    local token = tostring(text or ""):match("^%s*(%d+)%s*$")
    local n = token and tonumber(token)
    if n and n <= 1e7 then return n end
end

function M.new()
    local queue = { state = { latched = false, ready_at = 0, signature = nil }, selected = {},
        catalog = M.dungeons, role_names = M.role_names, role = M.role, count = 0, ids = "" }
    local function rebuild()
        local ids = {}
        for _, row in ipairs(M.dungeons) do
            if queue.selected[row[1]] then ids[#ids+1] = row[1] end
        end
        queue.ids, queue.count = table.concat(ids, ","), #ids
    end
    -- fieldstore reads and restores the existing queue_dungeons key.
    function queue:get_text() return self.ids end
    function queue:set_buffer(text)
        self.selected = {}
        for _, id in ipairs(M.parse_ids(text)) do self.selected[id] = true end
        rebuild()
    end
    function queue.toggle(id)
        queue.selected[id] = not queue.selected[id]
        rebuild()
    end

    --- Clear the category, select the saved dungeons, then join with the detected role.
    --- Returns "queued" once the join request has been submitted.
    function queue.tick(api, ctx, now)
        local st = queue.state
        local category, flags = M.CATEGORY, ctx.role
        if not ctx.enabled or not M.role_names[flags] or queue.count == 0 then
            st.latched, st.ready_at = false, 0
            return nil
        end
        local signature = queue.ids .. ":" .. flags
        if signature ~= st.signature then
            st.signature, st.latched, st.ready_at = signature, false, now + M.FIRST_DELAY_S
        end
        if st.ready_at == 0 then st.ready_at = now + M.FIRST_DELAY_S end
        if ctx.in_instance or ctx.busy or ctx.proposal or (tonumber(ctx.party_others) or 0) >= M.FULL_PARTY then
            -- inside, fighting, offered a group, or grouped full: wait, and queue again afterwards
            if ctx.in_instance then st.latched = false end
            st.ready_at = now + M.DELAY_S
            return nil
        end
        if st.latched or now < st.ready_at then return nil end
        st.ready_at = now + M.DELAY_S
        if not api.clear(category) then return end
        for _, id in ipairs(M.parse_ids(queue.ids)) do
            if not api.select(category, id) then return end
        end
        if not api.join(category, flags) then return end
        st.latched = true
        if api.log then api.log("Dungeon Finder request sent as " .. M.role_names[flags] .. " for " .. queue.count .. " dungeon(s).") end
        return "queued"
    end

    return queue
end

return M
