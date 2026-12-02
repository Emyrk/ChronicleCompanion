-- Deterministic client fixture. No wall clock, files, network, or shared harness.
strfind, strsub, strlen, strlower = string.find, string.sub, string.len, string.lower
local fixture = { now = 100, writes = {}, messages = {}, frames = {} }
GetTime = function() return fixture.now end
Chronicle_IsUrsolClient = function() return true end
GetNumRaidMembers = function() return 1 end
GetNumPartyMembers = function() return 0 end
UnitName = function(unit) return unit == "player" and "Tester" or "Boss" end
UnitExists = function() return true end
UnitIsPlayer = function() return false end
UnitCanAttack = function() return true end
Chronicle = { Print = function(self, text) table.insert(fixture.messages, text) end }
ChronicleLog = { events = {}, units = { logged = {}, staleTimeout = 60 } }
time = function() return fixture.now end
function ChronicleLog:CheckUnit() end
function ChronicleLog:WriteZoneInfo() end
function ChronicleLog:Enable() end
function ChronicleLog:CreateOptionsPanel() end
function ChronicleLog:RefreshOptionsPanel() end
function ChronicleLog:Write4(event, guid, name, source, list)
    table.insert(fixture.writes, { event, guid, name, source, list })
end
CreateFrame = function()
    local f = { events = {} }
    function f:SetScript(key, callback) self[key] = callback end
    function f:RegisterEvent(event) self.events[event] = true end
    function f:UnregisterEvent(event) self.events[event] = nil end
    table.insert(fixture.frames, f)
    return f
end
dofile("advancedlogging/ursol.lua")
return fixture
