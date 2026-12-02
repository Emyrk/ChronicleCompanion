-- Isolated diagnostic fixture, deliberately independent of filter/harness tests.
strfind, strsub, strlen, strlower = string.find, string.sub, string.len, string.lower
cgmatch = string.gfind
local now, raid, attackable = 100, 1, true
GetTime = function() return now end
Chronicle_IsUrsolClient = function() return true end
GetNumRaidMembers = function() return raid end
GetNumPartyMembers = function() return 0 end
UnitName = function(unit) return unit == "player" and "Tester" or "Boss" end
UnitExists = function() return true end
UnitIsPlayer = function() return false end
UnitCanAttack = function() return attackable end
GetRealZoneText = function() return "Test zone" end
date = function() return "2000-01-01 00:00:00" end
local messages, sent, files = {}, {}, {}
Chronicle = { Print = function(self, text) table.insert(messages, text) end }
ChronicleLog = { events = {} }
function ChronicleLog:WriteZoneInfo() end
function ChronicleLog:Enable() end
function ChronicleLog:CreateOptionsPanel() end
function ChronicleLog:RefreshOptionsPanel() end
CreateFrame = function()
    local f = { events = {} }
    function f:SetScript(key, callback) self[key] = callback end
    function f:RegisterEvent(event) self.events[event] = true end
    function f:UnregisterEvent(event) self.events[event] = nil end
    return f
end
local failWrite = false
WriteCustomFile = function(name, text, mode)
    assert(mode == "a")
    if failWrite then return false end
    files[name] = (files[name] or "") .. text
end
local original = function(prefix, text, channel, target)
    table.insert(sent, { prefix, text, channel, target })
    return "sent", 42
end
SendAddonMessage = original
dofile("file.lua")
dofile("advancedlogging/ursol.lua")
dofile("slash.lua")
local u = ChronicleUrsol
assert(not u.debug and SendAddonMessage == original, "capture must be opt-in")
u:ThreatDebug("invalid")
assert(not u.debug)
WriteCustomFile = nil
u:ThreatDebug("")
assert(not u.debug and SendAddonMessage == original, "reject missing file API")
WriteCustomFile = function(name, text, mode)
    assert(mode == "a")
    if failWrite then return false end
    files[name] = (files[name] or "") .. text
end
Chronicle:HandleSlashCommand("threatdebug")
local d = u.debug
local frame = d.frame
local wrapper = SendAddonMessage
assert(d and frame.events.CHAT_MSG_ADDON and frame.OnUpdate)
local warned = false
for _, text in ipairs(messages) do
    if string.find(text, "ALL received addon messages", 1, true) then warned = true end
end
assert(warned, "privacy warning required")
u:ThreatDebug("")
assert(u.debug == d and SendAddonMessage == wrapper, "repeat start must not stack")
for i = 0, 5 do now = 100 + i; frame.OnUpdate() end
local expected = { "limit=40", "limit=5", "limit=20", "limit=11", "limit=40", "limit=10" }
for i = 1, 6 do assert(sent[i][2] == expected[i] and sent[i][3] == "RAID") end
frame.OnUpdate()
assert(table.getn(sent) == 6, "at most once per second")
local a, b = SendAddonMessage("TWT_UDTSv4_TM", "limit=4", "PARTY", "Someone")
assert(a == "sent" and b == 42 and sent[7][4] == "Someone", "preserve send arguments/returns")
u:QueryThreat()
assert(sent[8][2] == "limit=10", "normal query limit unchanged")
arg1, arg2, arg3, arg4 = "UNRELATED", "private\ttext\nnext\r\\", "RAID", "Other"
frame.OnEvent()
u:DebugReceive("THREAT", "TWTv4=A:0:10:1:1;B:0:9:1:1;#TMTv1=x", "RAID", "Server")
now = 105.25
u:DebugReceive("THREAT", "part two", "RAID", "Server")
assert(d.answers == 1 and d.maxEntries == 2 and d.followups == 1)
now = 105.5
u:DebugReceive("THREAT", "not a followup", "RAID", "Server")
assert(d.followups == 1, "strict followup window")
now = 130
frame.OnUpdate()
assert(not u.debug and SendAddonMessage == original)
assert(not frame.events.CHAT_MSG_ADDON and not frame.OnEvent and not frame.OnUpdate)
local text = files[d.file]
assert(string.find(text, "UNRELATED", 1, true) and string.find(text, "private\\ttext\\nnext\\r\\\\", 1, true))
assert(string.find(text, "chronicle-debug", 1, true))
assert(string.find(text, "\tchronicle\n", 1, true))
assert(string.find(text, "other addon", 1, true))
assert(string.find(text, "most players in one answer 2", 1, true))
-- Append retention, reuse frame, stop command, and probe opt-in.
now = 200
Chronicle:HandleSlashCommand("threatdebug probe")
assert(u.debug.frame == frame)
u:DebugTick()
now = 201
u:DebugTick()
assert(sent[10][2] == "limit=40;offset=10")
Chronicle:HandleSlashCommand("threatdebug stop")
assert(strlen(files[d.file]) > strlen(text), "captures append, never overwrite")
-- Safe hook lifecycle when a later addon wraps our function.
now = 300
u:ThreatDebug("")
local inner = SendAddonMessage
local later = function(prefix, text, channel, target) return inner(prefix, text, channel, target) end
SendAddonMessage = later
u:ThreatDebugStop()
assert(SendAddonMessage == later, "never clobber a later addon's hook")
u:ThreatDebug("")
assert(SendAddonMessage == later, "do not stack retained wrappers")
assert(SendAddonMessage("TWT_UDTSv4_TM", "x", "RAID") == "sent")
u:ThreatDebugStop()
-- Absent send API, group, and invalid target: receive-only capture still works.
SendAddonMessage = nil
now = 400
u:ThreatDebug("")
u:DebugTick()
u:ThreatDebugStop()
SendAddonMessage = original
raid = 0
now = 500
u:ThreatDebug("")
u:DebugTick()
assert(u.debug.sends == 0)
raid, attackable = 1, false
now = 501
u:DebugTick()
assert(u.debug.sends == 0)
u:ThreatDebugStop()
attackable = true
-- Buffer bound stops, flushes, and releases callbacks; writer failure is reported.
now = 600
u:ThreatDebug("")
u:DebugReceive("SPAM", string.rep("x", 1024 * 1024 + 1), "RAID", "Other")
assert(not u.debug and SendAddonMessage == original and not frame.OnUpdate)
now = 700
failWrite = true
u:ThreatDebug("")
u:ThreatDebugStop()
assert(not u.debug and string.find(messages[table.getn(messages)], "could not write", 1, true))
print("threat_debug_test.lua: ok")
