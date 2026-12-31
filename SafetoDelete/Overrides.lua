local _, ns = ...

-- Edge-case table. Keyed by itemID. Entries here are checked BEFORE the default logic.
-- Entries you create in game with /std add are saved separately and win over this file.
--
-- Fields (all optional):
--   level  = "red" | "yellow" | "green"   forces the result
--   reason = "text"                       replaces the default tooltip rationale
--   quests = { questID, questID, ... }    result is derived from these quests:
--                                           any quest in your log      -> red
--                                           all quests completed       -> green
--                                           otherwise                  -> yellow
--
-- Examples (placeholder IDs, replace with real ones):
--   [11111] = { quests = { 2222, 2223 } },
--   [33333] = { level = "green", reason = "Vendor junk, the quest was removed from the game." },
--   [44444] = { level = "red",   reason = "Needed for a later chain step even after turn-in." },

ns.Overrides = {
}
