-- ============================================================================
-- Auto BG - data/bg_info.lua
-- 3.26.0 (user 2026-12-15): the WoW Forever battlegrounds - level, format, how a
-- match is won, the marks and the rank points for a win / a loss. Shown on the
-- Battleground tab (window.lua); rows above the character's level are greyed.
-- map = the instance map id core.get_map_id() answers inside it (pvp.lua BG_DEST
-- uses the same three); Darkspear Islands' map id is not known yet (nil).
-- ============================================================================
return {
    { key = "wsg", name = "Warsong Gulch", map = 489, min_level = 10, level_text = "10",
      format = "10v10", win = "Capture 3 enemy flags",
      marks_win = 3, marks_loss = 1, rank = true, rank_win = 150, rank_loss = 35 },
    { key = "ab", name = "Arathi Basin", map = 529, min_level = 20, level_text = "20",
      format = "15v15", win = "Reach 2,000 resources",
      marks_win = 3, marks_loss = 1, rank = true, rank_win = 150, rank_loss = 35 },
    { key = "di", name = "Darkspear Islands", map = nil, min_level = 30, level_text = "30",
      format = "15v15", win = "Reach the resource target (reported 1,500-2,000)",
      marks_win = 3, marks_loss = 1, rank = true, rank_win = 150, rank_loss = 35 },
    { key = "av", name = "Alterac Valley", map = 30, min_level = 50, level_text = "50-51",
      format = "40v40", win = "Defeat the enemy commander / push objectives",
      marks_win = 3, marks_loss = 1, rank = false },
}
