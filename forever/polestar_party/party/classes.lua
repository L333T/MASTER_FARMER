-- ============================================================================
-- Master Farmer - Polestar Party
-- Class registry and Start gate (required as "party/classes": a sibling file of the party/classes folder, so the plain scripts-folder loader finds it too)
-- ============================================================================
-- Only the classes registered in REGISTRY run. classes.get(class_file) takes the
-- Blizzard class file string ("MAGE") and returns its ClassModule or nil.
-- classes.gate(me) is what Start and the update tick ask: it returns
-- ok, module_or_note - the module when the player's class is registered, otherwise
-- false and the note shown to the user.
-- ============================================================================

local REGISTRY = {
    MAGE = "party/classes/mage",
}

local classes = {}

classes.NOT_SUPPORTED_NOTE = "Polestar Party supports Mage only"

--- ClassModule for a class file ("MAGE"), or nil for any class that is not registered.
function classes.get(class_file)
    local name = type(class_file) == "string" and REGISTRY[class_file] or nil
    if not name then return nil end
    local ok, mod = pcall(require, name)
    if ok and type(mod) == "table" then return mod end
    return nil
end

--- The registered ClassModule whose supports(me) is true for this player, or nil.
function classes.for_player(me)
    if not me then return nil end
    for class_file in pairs(REGISTRY) do
        local mod = classes.get(class_file)
        if mod and type(mod.supports) == "function" and mod.supports(me) == true then
            return mod
        end
    end
    return nil
end

--- The gate for a class id read earlier (the render-pass cache): same answer as gate(me).
function classes.gate_class_id(class_id)
    return classes.gate({ get_class = function() return class_id end })
end

--- The Start / tick gate. true, ClassModule for a supported class; false, note otherwise.
function classes.gate(me)
    local mod = classes.for_player(me)
    if mod then return true, mod end
    return false, classes.NOT_SUPPORTED_NOTE
end

return classes
