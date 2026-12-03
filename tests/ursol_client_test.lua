local build = "5875"

GetBuildInfo = function()
    return "1.12.1", build, ""
end

dofile("util.lua")

assert(Chronicle_IsUrsolClient() == false, "native 1.12 build must not be detected as Ursol")
build = "7272"
assert(Chronicle_IsUrsolClient() == true, "build 7272 must be detected as Ursol")

-- Native clients can expose the unit-data capabilities through Nampower,
-- ClassicAPI, and SuperWoW. Only threat stays tied to the Ursol client.
build = "5875"
local fieldValues = {}
GetUnitField = function(unit, field) return fieldValues[field] end
GetUnitGUID = function() return "0xF130000000000001" end
UnitPosition = function() return 1, 2, 3, 4 end
GetRaidTargetIndex = function() return 1 end
GetTime = function() return 100 end

strfind = string.find
strlen = string.len
strlower = string.lower
strsub = string.sub

local messages = {}
Chronicle = {
    Print = function(self, message)
        table.insert(messages, message)
    end,
}

ChronicleLog = {
    events = {},
    enabled = false,
}
function ChronicleLog:CheckUnit() end
function ChronicleLog:WriteZoneInfo() end
function ChronicleLog:Enable() self.enabled = true end
function ChronicleLog:CreateOptionsPanel() end
function ChronicleLog:RefreshOptionsPanel() end

local frame
CreateFrame = function()
    frame = {}
    function frame:SetScript(name, callback)
        self[name] = callback
    end
    return frame
end

dofile("advancedlogging/ursol.lua")

local function HasEvent(name)
    for i = 1, table.getn(ChronicleLog.events) do
        if ChronicleLog.events[i] == name then return true end
    end
    return false
end

assert(ChronicleUrsol.caps.client == false, "native client must not pass the Ursol client gate")
assert(ChronicleUrsol.caps.fields == true, "Nampower fields must be detected on native clients")
assert(ChronicleUrsol.caps.position == true, "ClassicAPI positions must be detected on native clients")
assert(ChronicleUrsol.caps.marks == true, "raid marks must use provider capabilities")
assert(ChronicleUrsol:Available("unitState") == true, "unit state must be available with Nampower")
assert(ChronicleUrsol:Available("position") == true, "positions must be available with Nampower and ClassicAPI")
assert(ChronicleUrsol:Available("threat") == false, "threat must remain unavailable on native clients")
assert(ChronicleUrsol:MissingText("threat") == "needs the Ursol client", "threat must explain its client requirement")
assert(ChronicleUrsol:ThreatQueryActive() == false, "native clients must not query the Ursol threat API")
assert(HasEvent("UNIT_HEALTH_GUID"), "native clients with Nampower must register health events")
assert(HasEvent("UNIT_MANA_GUID"), "native clients with Nampower must register mana events")
assert(HasEvent("UNIT_RAGE_GUID"), "native clients with Nampower must register rage events")
assert(HasEvent("UNIT_ENERGY_GUID"), "native clients with Nampower must register energy events")
assert(HasEvent("UNIT_FLAGS_GUID"), "native clients with Nampower must register flags events")
assert(HasEvent("RAID_TARGET_UPDATE"), "native clients with GUID and mark APIs must register mark events")
assert(frame and frame.OnUpdate, "Ursol polling frame should still initialize safely")

local x, y, z, mapId = ChronicleUrsol:Position("player")
assert(x == 2 and y == 1 and z == 3 and mapId == 4, "ClassicAPI positions must normalize x and y")

fieldValues.health = 321
fieldValues.maxHealth = 654
fieldValues.bytes0 = 16777216
fieldValues.power2 = 550
fieldValues.maxPower2 = 1000
local snapshot = ChronicleUrsol:Snapshot("0xF130000000000001", "player")
assert(snapshot.hp == 321 and snapshot.maxHp == 654, "snapshot must include current and max health")
assert(snapshot.powerType == 1 and snapshot.power == 55 and snapshot.maxPower == 100,
    "snapshot must include rage on the normal 0-100 scale")
assert(snapshot.x == 2 and snapshot.y == 1 and snapshot.z == 3 and snapshot.map == 4,
    "snapshot must include normalized ClassicAPI coordinates")

-- The coordinate-order fix first shipped in ClassicAPI 1.24.0. Keep the
-- unversioned fallback above, and cover both sides of the release boundary.
local versions = {12309, "12309", 12400, "12400", 12402, 20000, "unknown"}
for _, version in ipairs(versions) do
    CLASSIC_API_VERSION = version
    ChronicleUrsol:DetectCaps()
    local fixedOrder = tonumber(version) and tonumber(version) >= 12400
    local expectedX, expectedY = 2, 1
    if fixedOrder then expectedX, expectedY = 1, 2 end
    x, y, z, mapId = ChronicleUrsol:Position("player")
    assert(x == expectedX and y == expectedY and z == 3 and mapId == 4,
        "ClassicAPI coordinate order must match version " .. version)
    snapshot = ChronicleUrsol:Snapshot("0xF130000000000001", "player")
    assert(snapshot.x == expectedX and snapshot.y == expectedY and snapshot.z == 3 and snapshot.map == 4,
        "snapshot coordinate order must match ClassicAPI version " .. version)
end

-- SuperWoW may own UnitPosition even with a new ClassicAPI loaded.
CLASSIC_API_VERSION = 12400
UnitPosition = function() return 5, 6, 7 end
ChronicleUrsol:DetectCaps()
assert(ChronicleUrsol.positionApi == "superwow", "three-value UnitPosition must be detected as SuperWoW")
x, y, z, mapId = ChronicleUrsol:Position("player")
assert(x == 5 and y == 6 and z == 7 and mapId == nil, "SuperWoW positions must keep their coordinate order")

-- Position polling includes healthy pets without waiting for health events.
local raidCount, partyCount = 0, 0
GetNumRaidMembers = function() return raidCount end
GetNumPartyMembers = function() return partyCount end
local playerGuid = "0x0000000000000001"
local petGuid = "0xF140000000000001"
local units = { player = playerGuid, pet = petGuid }
local lookups, positionCalls, stateWrites = 0, 0, {}
GetUnitGUID = function(unit)
    lookups = lookups + 1
    return units[unit]
end
local petX = 10
UnitPosition = function(unit)
    positionCalls = positionCalls + 1
    return petX, 20, 30
end
function ChronicleLog:Write10(event, guid, hp, maxHp, power, maxPower, powerType, map, x, y, z)
    assert(event == "UNIT_STATE")
    stateWrites[guid] = (stateWrites[guid] or 0) + 1
end
local function Poll()
    ChronicleUrsol:PollPositions()
    ChronicleUrsol:FlushDirty()
end
Poll()
assert(stateWrites[petGuid] == 1, "healthy stationary pet needs an initial position")
Poll()
assert(stateWrites[petGuid] == 1, "unchanged pet must not emit duplicate state")
petX = petX + 0.2
Poll()
assert(stateWrites[petGuid] == 1, "sub-threshold pet movement must not emit state")
petX = petX + 1
Poll()
assert(stateWrites[petGuid] == 2, "pet movement must emit state without health events")

units.pet = nil
positionCalls = 0
Poll()
assert(positionCalls == 1, "missing pets must not take snapshots")
local replacement = "0xF140000000000002"
units.pet = replacement
Poll()
assert(stateWrites[replacement] == 1, "resummon must resolve a new GUID at unchanged roster size")

partyCount = 4
for i = 1, 4 do
    units["party" .. i] = "0x000000000000000" .. (i + 1)
    units["partypet" .. i] = "0xF14000000000000" .. (i + 2)
end
Poll()
for i = 1, 4 do
    assert(stateWrites[units["partypet" .. i]] == 1, "party pets must be sampled")
end

raidCount = 40
for i = 1, 40 do
    units["raid" .. i] = string.format("0x000000000000%04X", i)
    units["raidpet" .. i] = string.format("0xF14000000000%04X", i + 1)
end
-- Our own pet is represented by raidpet1, not polled again via pet.
ChronicleUrsol.lastData = {}
stateWrites = {}
lookups, positionCalls = 0, 0
Poll()
assert(lookups == 80, "full raid poll must stay bounded to 40 players and 40 pets")
assert(positionCalls == 80, "full raid must snapshot each player and pet once")
assert(stateWrites[replacement] == 1, "own raid pet must not be duplicated")
units.raidpet2 = units.raidpet1
positionCalls = 0
Poll()
assert(positionCalls == 79, "aliased pet GUIDs must share one snapshot")
raidCount, partyCount = 0, 0
lookups = 0
Poll()
assert(lookups == 2, "leaving the group must drop stale group pet tokens")

UnitPosition = nil
ChronicleUrsol:DetectCaps()
assert(ChronicleUrsol.caps.position == false, "positions must be unavailable without ClassicAPI or SuperWoW")
assert(ChronicleUrsol:Available("unitState") == true, "missing positions must not disable health and resources")
assert(ChronicleUrsol:MissingText("position") == "needs ClassicAPI or SuperWoW",
    "missing position providers must have a focused explanation")

local writes = 0
ChronicleUrsol.WriteUnitState = function() writes = writes + 1 end
ChronicleLog:UNIT_HEALTH_GUID("0xF130000000000002", 0, 1, 1, 0, 0, 0)
assert(writes == 0, "target or mouseover flags alone must not log an untracked unit")
ChronicleLog:UNIT_HEALTH_GUID("0xF130000000000002", 1, 0, 0, 0, 0, 0)
assert(writes == 1, "player and grouped unit events must log immediately")
ChronicleUrsol.hostiles["0xF130000000000003"] = GetTime()
ChronicleLog:UNIT_HEALTH_GUID("0xF130000000000003", 0, 0, 0, 0, 0, 0)
assert(writes == 2, "tracked hostile unit events must log immediately")

ChronicleUrsol:Status()
assert(string.find(messages[1], "client: native 1.12", 1, true),
    "native client status must report provider-based support")

build = "7272"
ChronicleUrsol:DetectCaps()
assert(ChronicleUrsol.caps.client == true, "Ursol client gate must accept build 7272")
assert(ChronicleUrsol:Available("unitState") == true, "unit data capabilities must remain available on build 7272")
assert(ChronicleUrsol:Available("threat") == true, "Ursol threat logging must be available on build 7272")

print("ursol_client_test.lua: ok")
