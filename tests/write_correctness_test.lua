GetBuildInfo = function()
    return "1.12.1", "5875", ""
end

dofile("util.lua")
dofile("advancedlogging/core.lua")

GetTime = function()
    return 2
end
ChronicleLog.timeOffset = 1000

local function resetBuffer()
    ChronicleLog.buffer = {}
    ChronicleLog.bufferSize = 0
    ChronicleLog.pendingFlush = nil
end

local function baselineLine(write)
    resetBuffer()
    write()
    assert(ChronicleLog.bufferSize == 1, "baseline should write exactly one line")
    return ChronicleLog.buffer[1]
end

local function assertEquivalent(name, baseline, fixed)
    local expected = baselineLine(baseline)
    resetBuffer()
    fixed()
    assert(ChronicleLog.bufferSize == 1, name .. " should write exactly one line")
    assert(ChronicleLog.buffer[1] == expected,
        name .. " differs: expected " .. tostring(expected) .. ", got " .. tostring(ChronicleLog.buffer[1]))
end

assertEquivalent("Write0",
    function() ChronicleLog:Write("BENCH0") end,
    function() ChronicleLog:Write0("BENCH0") end)
assertEquivalent("Write1",
    function() ChronicleLog:Write("BENCH1", "alpha") end,
    function() ChronicleLog:Write1("BENCH1", "alpha") end)
assertEquivalent("Write2",
    function() ChronicleLog:Write("BENCH2", 42, true) end,
    function() ChronicleLog:Write2("BENCH2", 42, true) end)
assertEquivalent("Write3 with middle nil",
    function() ChronicleLog:Write("BENCH", "x", nil, "z") end,
    function() ChronicleLog:Write3("BENCH", "x", nil, "z") end)
assert(ChronicleLog.buffer[1] == "1002000|BENCH|x||z", "middle nil should produce an empty field")
assertEquivalent("Write4",
    function() ChronicleLog:Write("BENCH4", "", -7, 1.25, false) end,
    function() ChronicleLog:Write4("BENCH4", "", -7, 1.25, false) end)
assertEquivalent("Write5 with trailing nil",
    function() ChronicleLog:Write("BENCH5", "a", "b", "c", "d", nil) end,
    function() ChronicleLog:Write5("BENCH5", "a", "b", "c", "d", nil) end)
assertEquivalent("Write6",
    function() ChronicleLog:Write("BENCH6", "a|b", 2, true, "", nil, "tail") end,
    function() ChronicleLog:Write6("BENCH6", "a|b", 2, true, "", nil, "tail") end)
assertEquivalent("Write7",
    function() ChronicleLog:Write("BENCH7", 1, 2, 3, 4, 5, 6, 7) end,
    function() ChronicleLog:Write7("BENCH7", 1, 2, 3, 4, 5, 6, 7) end)
assertEquivalent("Write8",
    function() ChronicleLog:Write("BENCH8", "a", "b", "c", "d", "e", "f", "g", "h") end,
    function() ChronicleLog:Write8("BENCH8", "a", "b", "c", "d", "e", "f", "g", "h") end)
assertEquivalent("Write9",
    function() ChronicleLog:Write("BENCH9", 1, "two", nil, false, 5.5, "six", "", "eight", 9) end,
    function() ChronicleLog:Write9("BENCH9", 1, "two", nil, false, 5.5, "six", "", "eight", 9) end)
assertEquivalent("Write10",
    function() ChronicleLog:Write("BENCH10", 1, 2, 3, 4, 5, 6, 7, 8, 9, 10) end,
    function() ChronicleLog:Write10("BENCH10", 1, 2, 3, 4, 5, 6, 7, 8, 9, 10) end)
assertEquivalent("Write11 with trailing nil",
    function() ChronicleLog:Write("BENCH11", 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, nil) end,
    function() ChronicleLog:Write11("BENCH11", 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, nil) end)
assertEquivalent("Write12",
    function() ChronicleLog:Write("BENCH12", "one", 2, true, nil, "five", 6.25, false, "", "nine|pipe", 10, 11, 12) end,
    function() ChronicleLog:Write12("BENCH12", "one", 2, true, nil, "five", 6.25, false, "", "nine|pipe", 10, 11, 12) end)


-- The merged Ursol schema appends mapId as the sixth ZONE_INFO field. Verify
-- WriteZoneInfo preserves that field while using the fixed-arity writer.
resetBuffer()
strlower = string.lower
ChronicleCompanionCharDB = { lastInstanceIds = {} }
GetRealZoneText = function() return "Zul'Gurub" end
GetNumSavedInstances = function() return 0 end
UnitIsGhost = function() return nil end
GetInstanceInfo = function()
    return "Zul'Gurub", "raid", 20, "Raid", 40, 0, false, 309
end
ChronicleLog.IsInInstance = function() return true, "raid" end
ChronicleLog.WriteHeader = function() end
ChronicleLog:WriteZoneInfo(true)
assert(ChronicleLog.buffer[1] == "1002000|ZONE_INFO|Zul'Gurub||1|raid|0|309",
    "ZONE_INFO must append the ClassicAPI mapId")

-- The header must query Nampower's API, not the absent legacy version global.
UnitExists = function() return true, "player-guid" end
GetRealmName = function() return "Realm" end
GetAddOnMetadata = function() return "1.3" end
GetCVar = function() return "200" end
time = function() return 0 end
date = function() return "fixed-time" end
SUPERWOW_VERSION = "2.2"
NAMPOWER_VERSION = nil
GetNampowerVersion = function() return 4, 6, 1 end
local function assertHeaderVersion(version)
    local expected = "HEADER|player-guid|Realm|Zul'Gurub|1.3|2.2|" .. version
        .. "||1.12.1|5875||fixed-time|fixed-time|200||"
    assert(ChronicleLog:GenerateHeader() == expected,
        "Header must preserve field positions and report the Nampower API version")
end
assertHeaderVersion("4.6.1")
NAMPOWER_VERSION = "stale-version"
assertHeaderVersion("4.6.1")
GetNampowerVersion = nil
NAMPOWER_VERSION = nil
assertHeaderVersion("")

print("write correctness tests passed")
