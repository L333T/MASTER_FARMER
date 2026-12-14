-- ============================================================================
-- Auto BG - data/wsg_mesh.lua
-- Warsong Gulch structural mesh: nodes + edges (2.41.0)
-- ============================================================================
-- From the user's WSG_Mesh.lua example (2026-10-27, "add waypoint locations into
-- the auto_bg product ... create intelligent objectives and intelligent movement").
-- Kept as given.
--
-- COORDINATE SYSTEM - different from data/wsg_tracks.lua. Here `x` and `y` are
-- UI MAP FRACTIONS (0..1) on ui_map 443, and `z` is a WORLD height. wsg_mesh.lua
-- turns each node into a world position at run time:
--   x, y -> core.game_ui.get_world_pos_from_map_pos(443, vec2(x, y))  (world x / y,
--           no z - the stub says "just missing z height")
--   z    -> the level: Warsong Gulch stacks floors (flag room floor, balcony and
--           roof share one x / y), so z picks WHICH floor, and Sentinel's own
--           floors at that x / y are snapped to the nearest one.
--
-- THE DATA IS NEVER TRUSTED (the same rule as data/wsg_tracks.lua, and the reason
-- for it: that file's bundled midfield y 1227.8 lies outside the field Auto BG's
-- own logs recorded at x 1200-1513 / y 1395-1555, so those tracks are refused).
-- Every node here is converted, bounds-checked against the recorded field, snapped
-- to a real navmesh floor and then path-checked against Sentinel before it is used;
-- a node that fails is dropped and every edge touching it is dropped with it.
-- Edges are structure (how the base connects), which survives a coordinate fix -
-- that is the part of the example worth keeping.
--
-- area: "Alliance" / "Horde" / "Midfield". type: walk / stairs / ramp / tunnel.
-- cost: a multiplier on the real 3D distance (stairs and ramps are slower).
-- ============================================================================

return {
    battleground = "warsong_gulch",
    ui_map = 443,
    instance_map = 489,

    nodes = {
        -- --- ALLIANCE BASE ---
        [1]  = { x = 0.273, y = 0.141, z = 362.4, name = "Alliance Flag Room Floor", area = "Alliance" },
        [2]  = { x = 0.271, y = 0.112, z = 366.8, name = "Alliance Flag Room Balcony", area = "Alliance" },
        [3]  = { x = 0.285, y = 0.165, z = 358.2, name = "Alliance Flag Room To Ramp Exit", area = "Alliance" },
        [4]  = { x = 0.292, y = 0.114, z = 374.5, name = "Alliance Roof Top Level", area = "Alliance" },
        [5]  = { x = 0.281, y = 0.234, z = 348.1, name = "Alliance Outside Ramp Mid", area = "Alliance" },
        [6]  = { x = 0.254, y = 0.158, z = 351.3, name = "Alliance Flag Room To Tunnel Drop", area = "Alliance" },
        [7]  = { x = 0.232, y = 0.211, z = 336.5, name = "Alliance Tunnel Entrance Outside", area = "Alliance" },

        -- --- MIDFIELD ---
        [8]  = { x = 0.400, y = 0.350, z = 312.0, name = "Alliance Midfield Ingress", area = "Midfield" },
        [9]  = { x = 0.500, y = 0.500, z = 305.2, name = "Midfield Central Flag Spawn", area = "Midfield" },
        [10] = { x = 0.600, y = 0.650, z = 311.8, name = "Horde Midfield Ingress", area = "Midfield" },

        -- --- HORDE BASE ---
        [11] = { x = 0.768, y = 0.789, z = 335.8, name = "Horde Tunnel Entrance Outside", area = "Horde" },
        [12] = { x = 0.746, y = 0.842, z = 351.1, name = "Horde Flag Room To Tunnel Drop", area = "Horde" },
        [13] = { x = 0.719, y = 0.766, z = 347.9, name = "Horde Outside Ramp Mid", area = "Horde" },
        [14] = { x = 0.708, y = 0.886, z = 374.6, name = "Horde Roof Top Level", area = "Horde" },
        [15] = { x = 0.715, y = 0.835, z = 358.0, name = "Horde Flag Room To Ramp Exit", area = "Horde" },
        [16] = { x = 0.729, y = 0.888, z = 366.9, name = "Horde Flag Room Balcony", area = "Horde" },
        [17] = { x = 0.727, y = 0.859, z = 363.0, name = "Horde Flag Room Floor", area = "Horde" },
    },

    -- the flag rooms / objectives by name, so callers never hard-code an index
    objectives = {
        A = { flag_room = 1, balcony = 2, roof = 4, ramp = 5, tunnel = 7, ingress = 8 },
        H = { flag_room = 17, balcony = 16, roof = 14, ramp = 13, tunnel = 11, ingress = 10 },
        mid = 9,
    },

    edges = {
        -- --- ALLIANCE ---
        { from = 1,  to = 2,  cost = 1.2, type = "stairs" },   -- Floor up to Balcony
        { from = 1,  to = 3,  cost = 1.0, type = "walk" },     -- Floor to Ramp exit
        { from = 1,  to = 6,  cost = 1.0, type = "walk" },     -- Floor to Tunnel drop
        { from = 2,  to = 4,  cost = 1.1, type = "walk" },     -- Balcony out to Roof
        { from = 4,  to = 5,  cost = 1.5, type = "ramp" },     -- Roof down the outer Ramp
        { from = 3,  to = 5,  cost = 1.1, type = "ramp" },     -- Flag room exit to lower Ramp
        { from = 6,  to = 7,  cost = 1.4, type = "tunnel" },   -- Base down through the Tunnel

        -- --- INTO MIDFIELD ---
        { from = 5,  to = 8,  cost = 1.0, type = "walk" },
        { from = 7,  to = 8,  cost = 1.0, type = "walk" },
        { from = 8,  to = 9,  cost = 1.2, type = "walk" },
        { from = 10, to = 9,  cost = 1.2, type = "walk" },

        -- --- HORDE ---
        { from = 10, to = 13, cost = 1.0, type = "walk" },
        { from = 10, to = 11, cost = 1.0, type = "walk" },
        { from = 11, to = 12, cost = 1.4, type = "tunnel" },
        { from = 13, to = 14, cost = 1.5, type = "ramp" },
        { from = 13, to = 15, cost = 1.1, type = "ramp" },
        { from = 14, to = 16, cost = 1.1, type = "walk" },
        { from = 12, to = 17, cost = 1.0, type = "walk" },
        { from = 15, to = 17, cost = 1.0, type = "walk" },
        { from = 16, to = 17, cost = 1.2, type = "stairs" },
    },
}
