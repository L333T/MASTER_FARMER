-- ============================================================================
-- Master Farmer - Polestar Questing
-- Replace a scripts_data/ file safely (0.1.33, audit API-02)
-- ============================================================================
-- core.create_data_file(name) creates the file or empties it and answers a
-- boolean (core.lua.txt:732, "True when the file was created or emptied").
-- core.write_data_file APPENDS and never creates. So a refused create followed
-- by a write appends the new contents to the old ones: the write is skipped
-- then. get_data_file_size is the proof of the write (it waits for the queued
-- append, core.lua.txt write_data_file notes). Saved files are byte-exact (no
-- newline translation; checked on saved mfpq / mfz files 2026-12-07).
-- A failure is reported once per path until that path saves again.
-- ============================================================================

local M = {}
local reported = {}

local function report(path, why)
    if reported[path] then return end
    reported[path] = true
    pcall(core.log_warning, "[Master Farmer - Polestar Questing] could not save " .. tostring(path) .. ": " .. why)
end

--- Replace `path` with `body` (a string; "" leaves an empty file). True when the file now holds exactly `body`.
function M.replace(path, body)
    body = body or ""
    local okc, created = pcall(core.create_data_file, path)
    if not okc or created ~= true then
        report(path, "the file could not be created or emptied")
        return false
    end
    if body ~= "" then
        if not pcall(core.write_data_file, path, body) then
            report(path, "the write failed")
            return false
        end
    end
    local oks, size = pcall(core.get_data_file_size, path)
    if oks and type(size) == "number" and size ~= #body then
        report(path, string.format("the file holds %d bytes, expected %d", size, #body))
        return false
    end
    reported[path] = nil
    return true
end

-- The product's own saved-data folder (no other product's name in it). Files saved before 0.1.96 / PP 0.2.79 lived
-- in OLD_FOLDER; read() falls back to that copy until the file is saved again in FOLDER.
M.FOLDER = "mf_quest"
M.OLD_FOLDER = "mfzb"

--- Read `path` (FOLDER/<file>); when it is missing or empty, the same file in OLD_FOLDER. nil when neither reads.
function M.read(path)
    local ok, body = pcall(core.read_data_file, path)
    if ok and type(body) == "string" and body ~= "" then return body end
    local prefix = M.FOLDER .. "/"
    if type(path) == "string" and path:sub(1, #prefix) == prefix then
        local ok2, old = pcall(core.read_data_file, M.OLD_FOLDER .. "/" .. path:sub(#prefix + 1))
        if ok2 and type(old) == "string" and old ~= "" then return old end
    end
    return ok and body or nil
end

--- Tests: forget the reports.
function M._reset() reported = {} end

return M
