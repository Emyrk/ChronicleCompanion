-- A second installed copy must not replace globals or register more handlers.
if ChronicleCompanionLoaded then return end

-- =============================================================================
-- Initialization
-- =============================================================================

Chronicle:CreateEventFrame()
Chronicle:RegisterSlashCommands()
ChronicleMinimapButton:Init()

-- Claim the session after all files load, before ADDON_LOADED is dispatched.
-- This is intentionally not a saved variable, so /reload loads the addon again.
ChronicleCompanionLoaded = true
