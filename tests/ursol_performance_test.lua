-- Deterministic settings/scheduler regression checks (no wall-clock sleeps).
dofile("tests/ursol_client_test.lua")
local u = ChronicleUrsol
local now, inCombat = 100, false
-- GetTime is captured at load time, so advance its existing closure via a
-- fresh load of the addon with a controllable clock.
GetTime = function() return now end
UnitAffectingCombat = function() return inCombat end
ChronicleLog.SetSetting = function(self, key, value)
    ChronicleCompanionDB.advancedLog[key] = value
end
ChronicleCompanionDB = { advancedLog = {} }
dofile("advancedlogging/ursol.lua")
u = ChronicleUrsol
ChronicleLog.enabled = true
local calls = { target = 0, position = 0, marks = 0, query = 0, flush = 0 }
u.PollTargets = function() calls.target = calls.target + 1 end
u.PollPositions = function() calls.position = calls.position + 1 end
u.ScanMarks = function() calls.marks = calls.marks + 1 end
u.QueryThreat = function() calls.query = calls.query + 1 end
u.FlushDirty = function(self) calls.flush = calls.flush + 1; self.dirty = {} end
local cleaned = 0
u.Cleanup = function() cleaned = cleaned + 1 end
u.caps = { client = true, fields = true, position = true, marks = true }
u:InvalidateSettings()
local update = u.frame.OnUpdate
update()
local polls = calls.target
now = 100.01
update()
assert(calls.target == polls, "idle frame must not poll before interval")
local cfg = u:Cfg()
u:Set("targetInterval", 0.001)
u:Cfg() -- options/event code may rebuild the cache before the next frame
update()
assert(calls.target == polls + 1, "rebuilt cfg must wake scheduling immediately")
assert(u:Cfg() ~= cfg, "SetSetting must invalidate cfg")
cfg = u:Cfg()
ChronicleCompanionDB.advancedLog = { ursol_targetInterval = 0 }
now = now + 0.0001
update()
assert(u:Cfg() ~= cfg and calls.target == polls + 2, "replacement advancedLog must wake scheduling")
cfg = u:Cfg()
ChronicleCompanionDB = { advancedLog = { ursol_target = false, ursol_combat = false } }
assert(u:Cfg() ~= cfg and not u:Cfg().target, "replacement root must invalidate cfg")
u:Set("targetInterval", 0.25)
update()
inCombat = true
update()
assert(calls.position == 1 and calls.marks == 1, "entering combat must wake jobs")
u.markScanAt = now
update()
assert(calls.marks == 2, "scheduled mark scan must bypass idle frame")
u.dirty.test = true
local flushed = calls.flush
update()
assert(calls.flush == flushed + 1, "dirty state must bypass idle frame")
u:Set("unitState", false)
update()
local dirty = u.dirty
now = now + 0.01
update()
assert(u.dirty == dirty, "disabled unitState must reuse empty dirty table")
-- A server answer can enable auto queries without a settings write.
u:Set("position", false)
u:Set("marks", false)
u:Set("threatQuery", "auto")
u.threatServer, u.threatUnanswered, u.lastQuery = false, 10, 0
now = now + 0.01
update()
local queried = calls.query
u.threatServer = true
update()
assert(calls.query == queried + 1, "query availability change must wake scheduling")

-- Cleanup uses >5, not >=5: a due job must retry on the very next frame,
-- rather than waiting an artificial millisecond after the exact boundary.
u:Set("threatQuery", "off")
u.lastCleanup = now - 5
update()
local beforeCleanup = cleaned
now = now + 0.0001
update()
assert(cleaned == beforeCleanup + 1, "strict cleanup boundary must not defer the next frame")

u:DetectCaps()
assert(u.cfg == nil, "capability detection must invalidate cfg")
print("ursol_performance_test: OK")
