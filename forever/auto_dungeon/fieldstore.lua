-- Text settings that survive a reload (0.9.3). The live stub: text_input's save_input keeps
-- only a whole number 0..100000, restored on the first render in our own window; free text is
-- not saved, and text_input:set does nothing (set_buffer is the setter). So every text field
-- is kept in a data file here (create_data_file truncates, write_data_file appends).
local M = {}
local DIR = "master_farmer/products/auto_dungeon"
local FILE = DIR .. "/fields.txt"
local SAVE_GAP = 1.0

--- host: read_data_file, create_data_file, create_data_folder, write_data_file, time,
--- log_error. fields: { { name, element }, ... }
function M.new(host, fields)
    local store, saved, loaded = {}, {}, {}
    local drawn, restored, next_check = false, false, 0

    local function value(element)
        local ok, text = pcall(element.get_text, element)
        if ok and type(text) == "string" then return (text:gsub("[\r\n]", " ")) end
    end
    local function put(element, text) pcall(element.set_buffer, element, text) end

    local function apply()
        for _, field in ipairs(fields) do
            local text = loaded[field[1]]
            if text and value(field[2]) ~= text then put(field[2], text) end
        end
    end

    local function load()
        local ok, text = pcall(host.read_data_file, FILE)
        if ok and type(text) == "string" then
            for name, rest in text:gmatch("([%w_]+)=([^\n]*)") do loaded[name] = rest end
        end
        apply()
    end

    local function write(values)
        local rows = {}
        for _, field in ipairs(fields) do rows[#rows + 1] = field[1] .. "=" .. (values[field[1]] or "") end
        local content = table.concat(rows, "\n") .. "\n"
        local ok, err = pcall(function()
            local prefix = ""
            for part in DIR:gmatch("[^/]+") do
                prefix = prefix == "" and part or prefix .. "/" .. part
                host.create_data_folder(prefix)
            end
            assert(host.create_data_file(FILE) == true, "could not create " .. FILE)
            host.write_data_file(FILE, content)
            local stored = host.read_data_file(FILE)
            assert(type(stored) == "string" and stored:gsub("\r\n","\n") == content, "could not verify " .. FILE)
        end)
        if not ok and not store.reported then
            store.reported = true
            if host.log_error then pcall(host.log_error, "[Auto Dungeon] Text settings not saved: " .. tostring(err)) end
        end
        if ok then store.reported = false end
        return ok
    end

    --- Call from the window render callback: the native element restores its own saved
    --- number on this first draw, so ours are put back once more after it.
    function store.drawn() drawn = true end

    --- Call from the update callback; `now` forces a save (unload).
    function store.tick(force)
        if not drawn then return end
        if not restored then
            restored = true
            apply()
            for _, field in ipairs(fields) do saved[field[1]] = loaded[field[1]] end
        end
        local ok, now = pcall(host.time)
        now = ok and tonumber(now) or 0
        if not force and now < next_check then return end
        next_check = now + SAVE_GAP
        local changed, values = false, {}
        for _, field in ipairs(fields) do
            local text = value(field[2])
            values[field[1]] = text or saved[field[1]]
            if text and text ~= (saved[field[1]] or "") then changed = true end
        end
        if changed and write(values) then saved = values end
    end

    load()
    return store
end

return M
