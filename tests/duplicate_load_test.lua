-- Lua 5.0 regression test; run from the repository root.
local frames = {}
local methods = {}
local function noop() end
setmetatable(methods, { __index = function() return noop end })
function methods:SetScript(name, callback) self.scripts[name] = callback end
function methods:RegisterEvent(name) self.events[name] = true end
function methods:CreateTexture() return setmetatable({}, { __index = methods }) end
function CreateFrame(kind, name)
    local frame = setmetatable({ scripts = {}, events = {} }, { __index = methods })
    table.insert(frames, frame)
    if name then _G[name] = frame end
    return frame
end
function GetBuildInfo() return "1.12.1", "5875" end
function IsAddOnLoaded() return false end
SlashCmdList = {}
StaticPopupDialogs = {}
strlower = string.lower

-- Follow the TOC so future files must also respect the duplicate-load guard.
local files = {}
for line in io.lines("ChronicleCompanion.toc") do
    if string.find(line, "%.lua%s*$") then
        table.insert(files, (string.gsub(line, "\\", "/")))
    end
end
local function loadAddon()
    for _, path in ipairs(files) do assert(loadfile(path))() end
end

loadAddon()
assert(Chronicle and ChronicleLog and ChronicleMinimapButton.button,
    "The first copy must load normally")
assert(Chronicle.eventFrame.events.ADDON_LOADED, "The first copy must register events")
local frameCount = table.getn(frames)
local globals = {}
for name, value in pairs(_G) do globals[name] = value end
local slashCommand = SlashCmdList.CHRONICLE
local eventHandler = Chronicle.eventFrame.scripts.OnEvent
local wrappedCheckUnit = ChronicleLog.CheckUnit
local wrappedOpenOptions = ChronicleLog.OpenOptionsPanel

-- Repeat before ADDON_LOADED is dispatched, as happens with duplicate folders.
loadAddon()
assert(table.getn(frames) == frameCount, "A second copy must not create any frames")
for name, value in pairs(globals) do
    assert(_G[name] == value, "A second copy replaced global " .. name)
end
assert(SlashCmdList.CHRONICLE == slashCommand, "Slash handlers must not be replaced")
assert(Chronicle.eventFrame.scripts.OnEvent == eventHandler, "Event handlers must not be replaced")
assert(ChronicleLog.CheckUnit == wrappedCheckUnit, "Logging hooks must not be wrapped twice")
assert(ChronicleLog.OpenOptionsPanel == wrappedOpenOptions, "UI hooks must not be wrapped twice")
print("duplicate_load_test: OK")
