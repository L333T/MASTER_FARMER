-- Durable rotation snapshots. Keep the previous verified snapshot for recovery
-- because the host replaces files by truncating, then appending their contents.
local M = {}
local HEADER = "Auto Dungeon rotation v1\n"
-- v1 still: the DPS rotation prompt (2026-12-01) added the four geometry-aware
-- sublists (meleesingle, meleemulti, rangedsingle, rangedmulti) alongside the
-- original melee / ranged flat lists, which main.lua keeps as migration
-- sources (rotation_lists.lua); the same day's Rotation UI edit added "buffs"
-- (moved from the Supplies tab's single text field) - the on-disk shape and
-- its digits/commas data rule are otherwise unchanged, so no version bump is
-- needed either time.
local GROUPS = { mode = true, melee = true, ranged = true, healing = true, totems = true,
    meleesingle = true, meleemulti = true, rangedsingle = true, rangedmulti = true, buffs = true }
-- The host's data-file write/read round trip is not guaranteed byte-exact (other stores in
-- this product, e.g. fieldstore.lua, skip exact verification for the same reason); CRLF is
-- normalized before every comparison below so a line-ending translation never looks like a
-- corrupted save.
local function normalize(bytes)
    return type(bytes) == "string" and (bytes:gsub("\r\n", "\n")) or bytes
end
local function decode(bytes)
    bytes = normalize(bytes)
    if type(bytes) ~= "string" or bytes:sub(1, #HEADER) ~= HEADER or bytes:sub(-1) ~= "\n" then return nil end
    local value = bytes:sub(#HEADER + 1, -2)
    for row in value:gmatch("[^;]+") do
        local key, group, data = row:match("^(%d+/%d+)/([a-z]+)=(.*)$")
        if not key or not GROUPS[group]
            or (group == "mode" and data ~= "auto" and data ~= "preferred")
            or (group ~= "mode" and data:find("[^%d,]")) then return nil end
    end
    return value
end

function M.new(native, host, directory)
    local path = (directory or "master_farmer/products/auto_dungeon") .. "/rotation.txt"
    local reported = {}
    local function report(err)
        local message = "[Auto Dungeon] Rotation settings: " .. tostring(err)
        if not reported[message] then
            reported[message] = true
            if host.log_error then pcall(host.log_error, message) end
        end
    end
    local function read(file)
        local ok, bytes = pcall(host.read_data_file, file)
        if not ok then report(bytes) return nil end
        return decode(bytes)
    end
    local value = read(path) or read(path .. ".bak") or native:get_text() or ""
    local store = {}
    function store:get_text() return value end
    local function replace(file, data)
        assert(host.create_data_file(file) == true, "could not create " .. file)
        host.write_data_file(file, data)
        assert(normalize(host.read_data_file(file)) == normalize(data), "could not verify " .. file)
    end
    function store:save(next_value)
        local payload = HEADER .. next_value .. "\n"
        if decode(payload) == nil then report("invalid spell order") return false end
        local ok, err = pcall(function()
            local prefix = ""
            for part in path:match("^(.*)/"):gmatch("[^/]+") do
                prefix = prefix == "" and part or prefix .. "/" .. part
                host.create_data_folder(prefix)
            end
            -- Back up the committed value, including settings migrated from
            -- the native menu. A failed save never changes the combat order.
            replace(path .. ".bak", HEADER .. value .. "\n")
            replace(path, payload)
        end)
        if not ok then report(err) return false end
        value = next_value
        -- The file is authoritative; the menu field remains a migration aid.
        local synced, sync_error = pcall(function() native:set_buffer(value) end)
        if not synced then report(sync_error) end
        return true
    end
    return store
end
return M
