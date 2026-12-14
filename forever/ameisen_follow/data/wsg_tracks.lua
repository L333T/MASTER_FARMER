-- ============================================================================
-- Auto BG - data/wsg_tracks.lua
-- Warsong Gulch navigation tracks (2.35.0)
-- ============================================================================
-- From the user's JSON (2026-10-26, "warsong_gulch", faction alliance, map_id 443,
-- coordinate_system in_game_relative). Kept as given. wsg_tracks.lua VALIDATES every
-- waypoint against Sentinel inside the battleground before a track is used - a
-- track with a waypoint Sentinel has no path to is switched off for the match and
-- logged. (Checked 2026-10-26: Auto BG's own WSG logs put the field at x 1200-1513,
-- y 1395-1555; this data's "midfield" y 1227.8 lies outside that, so expect these
-- tracks to be refused until the coordinates are corrected.)
--
-- faction: "A" / "H" - the side whose base the tracks describe (our side only).
-- Each track's waypoints run from the first to the last; `to_home` is true when
-- the LAST waypoint is the flag room (else the FIRST is).
-- ============================================================================

return {
    battleground = "warsong_gulch",
    instance_map = 489,
    faction = "A",
    nodes = {
        flag_room = { x = 1007.2, y = 1425.4, z = 344.1 },
        balcony = { x = 1007.5, y = 1400.1, z = 352.5 },
        roof_exit = { x = 980.4, y = 1420.2, z = 351.9 },
        ramp_mid = { x = 955.1, y = 1395.8, z = 340.2 },
        tunnel_entrance = { x = 1010.4, y = 1460.8, z = 322.4 },
        graveyard = { x = 932.6, y = 1445.1, z = 335.7 },
        midfield = { x = 1006.5, y = 1227.8, z = 301.2 },
        leaves_hut = { x = 945.2, y = 1285.4, z = 303.5 },
    },
    tracks = {
        {
            id = "alliance_roof_run",
            description = "Flag room out through upper balcony down the side ramp to midfield",
            to_home = false,
            waypoints = {
                { x = 1007.2, y = 1425.4, z = 344.1 },
                { x = 1007.5, y = 1400.1, z = 352.5 },
                { x = 980.4, y = 1420.2, z = 351.9 },
                { x = 955.1, y = 1395.8, z = 340.2 },
                { x = 935.4, y = 1365.2, z = 324.6 },
                { x = 960.8, y = 1310.5, z = 311.2 },
                { x = 1006.5, y = 1227.8, z = 301.2 },
            },
        },
        {
            id = "alliance_tunnel_escape",
            description = "Flag room down through bottom tunnel exit out to midfield",
            to_home = false,
            waypoints = {
                { x = 1007.2, y = 1425.4, z = 344.1 },
                { x = 1011.8, y = 1442.3, z = 331.4 },
                { x = 1010.4, y = 1460.8, z = 322.4 },
                { x = 1025.6, y = 1410.1, z = 315.8 },
                { x = 1022.1, y = 1350.4, z = 308.2 },
                { x = 1006.5, y = 1227.8, z = 301.2 },
            },
        },
        {
            id = "alliance_corpse_run",
            description = "From Alliance graveyard back into the flag room via the main floor entrance",
            to_home = true,
            corpse_run = true,
            waypoints = {
                { x = 932.6, y = 1445.1, z = 335.7 },
                { x = 961.4, y = 1430.2, z = 330.1 },
                { x = 988.5, y = 1415.8, z = 326.4 },
                { x = 1007.2, y = 1425.4, z = 344.1 },
            },
        },
    },
}
