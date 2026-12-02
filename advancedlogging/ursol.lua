-- A second installed copy must not replace globals or register more handlers.
if ChronicleCompanionLoaded then return end

-- =============================================================================
-- ChronicleLog Ursol extensions
--
-- Extra log lines for deeper raid analysis on 1.12 clients, named after the
-- TurtleWoW 1.18.1 "Ursol" client used by the servers that came from it
-- (OctoWoW, Capybara, Ravencraft, ...). Each line type only runs when the client
-- has what it needs (see CAPS below): a plain 1.12 client with Nampower logs
-- what it can and never errors on the rest.
--
--   UNIT_STATE      health, power (with its type) and position of a unit, in one line
--   UNIT_TARGET    target of the hostile units in combat (who is tanking)
--   UNIT_COMBAT    a hostile unit enters / leaves combat (pulls, resets, evades)
--   RAID_MARK      raid target icons
--   THREAT         server threat table of a mob (TWThreat server API)
--   THREAT_TANK    "mobs I am tanking" table (TWThreat tank mode API)
--
-- Every line uses the usual TIMESTAMP|EVENT|field|... layout with event names
-- Chronicle does not know: Chronicle skips them, the separate analysis tool
-- reads them. Field order of existing events is never changed.
-- See URSOL_EVENTS.md for the format of each line.
--
-- Requirements, per line type:
--   UNIT_STATE, UNIT_TARGET, UNIT_COMBAT   Nampower GetUnitField (+ *_GUID events)
--   positions in UNIT_STATE                ClassicAPI or SuperWoW UnitPosition
--   RAID_MARK                              GetRaidTargetIndex + a GUID source
--                                          (Nampower GetUnitGUID or SuperWoW)
--   THREAT, THREAT_TANK                    a server with the TWThreat API; requests
--                                          stop by themselves when nobody answers
-- Lua 5.0 syntax only.
-- =============================================================================

local Ursol = {
    formatVersion = 2,
    hostiles = {},      -- [guid] = GetTime() of the last combat event involving it
    lastData = {},      -- [guid] = last UNIT_STATE written { hp, maxHp, power, maxPower, powerType, map, x, y, z }
    dirty = {},         -- [guid] = unit token or GUID to snapshot at the end of the frame
    lastTarget = {},    -- [guid] = last logged target guid
    inCombat = {},      -- [guid] = GetTime() of the last check that saw it in combat
    marks = {},         -- [guid] = raid icon index
    missingMarks = {},  -- [guid] = consecutive scans the mark was not seen in
    markScanAt = nil,   -- pending scan after RAID_TARGET_UPDATE
    lastThreat = {},    -- [mobGuid] = { list, time }
    fullThreat = {},    -- [mobGuid] = { count, time } of the longest recent "self" table
    caps = {},          -- what this client provides, see DetectCaps
    threatServer = nil, -- true once the server (or a group relay) answered a threat request
    threatUnanswered = 0, -- requests sent since the last answer
    lastQuery = 0,
    lastTargetPoll = 0,
    lastPosPoll = 0,
    lastMarkPoll = 0,
    lastCleanup = 0,
}
ChronicleUrsol = Ursol

local EMPTY_GUID = "0x0000000000000000"
local HOSTILE_TTL = 15          -- seconds a hostile stays tracked after its last event
local MAX_POLL_UNITS = 60       -- cap of hostile units polled per tick
local THREAT_API = "TWTv4="
local TANKMODE_API = "TMTv1="
local RELAY_API = "TWTRelayV2:"
local TANKSHARE_API = "PFTPTankV1:"
local UDTS_TM = "TWT_UDTSv4_TM"
-- auto mode: requests stop after this many without any answer (server without
-- the TWThreat API, e.g. a plain 1.12 server); one answer turns them back on
local MAX_UNANSWERED_QUERIES = 10

-- Default settings (stored in ChronicleCompanionDB.advancedLog with an "ursol_" prefix)
local DEFAULTS = {
    unitState = true,
    target = true,
    combat = true,
    targetInterval = 0.25,
    position = true,
    positionInterval = 1.0,
    positionMinMove = 0.5,
    marks = true,
    threat = true,
    threatQuery = "auto",   -- "auto": only if TWThreat / pfUI-ThreatPlates are not loaded, "on", "off"
    threatInterval = 1.0,
    threatLimit = 10,
}

-- Saved-variable names are reused on hot paths.
local DB_KEYS = {}
for key in pairs(DEFAULTS) do DB_KEYS[key] = "ursol_" .. key end

function Ursol:Get(key)
    local db = ChronicleCompanionDB and ChronicleCompanionDB.advancedLog
    if db then
        local value = db[DB_KEYS[key] or ("ursol_" .. key)]
        if value ~= nil then return value end
    end
    return DEFAULTS[key]
end

function Ursol:Set(key, value)
    ChronicleLog:SetSetting(DB_KEYS[key] or ("ursol_" .. key), value)
end

-- =============================================================================
-- Helpers
-- =============================================================================

local pcall, tonumber, pairs, next = pcall, tonumber, pairs, next
local floor, mod = math.floor, math.mod
local strsub, strfind, GetTime = strsub, strfind, GetTime

local function IsCreature(guid)
    return guid and strsub(guid, 1, 5) == "0xF13"
end

local function ValidGuid(guid)
    return guid and guid ~= "" and guid ~= EMPTY_GUID
end

local function SafeField(unit, field)
    local getField = GetUnitField
    if not getField then return nil end
    local ok, value = pcall(getField, unit, field)
    if ok then return value end
    return nil
end

local function GuidOf(unit)
    if GetUnitGUID then
        local ok, guid = pcall(GetUnitGUID, unit)
        if ok and ValidGuid(guid) then return guid end
    elseif SUPERWOW_VERSION then
        -- SuperWoW: UnitExists returns the GUID as its second value
        local ok, exists, guid = pcall(UnitExists, unit)
        if ok and exists and ValidGuid(guid) then return guid end
    end
    return nil
end

-- PERF (local change): unit tokens are built once; GroupTokens() returns a shared
-- list (read-only for callers) rebuilt only when the group size changes.
local RAID_TOKENS, RAID_TARGET_TOKENS = {}, {}
for i = 1, 40 do
    RAID_TOKENS[i] = "raid" .. i
    RAID_TARGET_TOKENS["raid" .. i] = "raid" .. i .. "target"
end
local PARTY_TOKENS = { "party1", "party2", "party3", "party4" }
RAID_TARGET_TOKENS["player"] = "playertarget"
for i = 1, 4 do RAID_TARGET_TOKENS["party" .. i] = "party" .. i .. "target" end
local groupTokens, groupTokensKey = {}, nil

local function GroupTokens()
    local raid = GetNumRaidMembers() or 0
    local party = GetNumPartyMembers() or 0
    local key = raid > 0 and raid or -party - 1
    if key == groupTokensKey then return groupTokens end
    groupTokensKey = key
    local tokens = {}
    if raid > 0 then
        for i = 1, raid do
            tokens[i] = RAID_TOKENS[i] or ("raid" .. i)
        end
    else
        tokens[1] = "player"
        for i = 1, party do
            table.insert(tokens, PARTY_TOKENS[i] or ("party" .. i))
        end
    end
    groupTokens = tokens
    return tokens
end

-- PERF (local change): prebuilt tokens instead of "raid" .. i on every iteration
local function UnitTokenByName(name)
    local raid = GetNumRaidMembers() or 0
    if raid > 0 then
        for i = 1, raid do
            local unit = RAID_TOKENS[i] or ("raid" .. i)
            if UnitName(unit) == name then return unit end
        end
    else
        for i = 1, (GetNumPartyMembers() or 0) do
            local unit = PARTY_TOKENS[i] or ("party" .. i)
            if UnitName(unit) == name then return unit end
        end
    end
    return nil
end

local function GroupChannel()
    if (GetNumRaidMembers() or 0) > 0 then return "RAID" end
    if (GetNumPartyMembers() or 0) > 0 then return "PARTY" end
    return nil
end

-- Detects which UnitPosition is active. ClassicAPI returns four values
-- (including mapID); SuperWoW returns x, y, z. When both DLLs are loaded the
-- last one to register wins, so the shape is checked at runtime.
function Ursol:DetectPositionApi()
    if not UnitPosition then
        self.positionApi = "none"
        return
    end
    local ok, a, b, c, d = pcall(UnitPosition, "player")
    if not ok or not a then
        self.positionApi = "unknown"
    elseif d ~= nil then
        self.positionApi = "classicapi"
    else
        self.positionApi = "superwow"
    end
end

--- Returns world x, y, z of a unit token or GUID, plus the Map.dbc id when the
--- API gives it (ClassicAPI), or nil.
function Ursol:Position(unit)
    if self.positionApi == "none" or not UnitPosition then return nil end
    local ok, a, b, c, d = pcall(UnitPosition, unit)
    if not ok or not a then return nil end
    if self.positionApi == "classicapi" then
        -- 1.24.0 fixed UnitPosition to return x, y instead of y, x.
        -- Builds without a usable version retain the legacy order.
        local version = tonumber(CLASSIC_API_VERSION)
        if version and version >= 12400 then return a, b, c, d end
        return b, a, c, d
    end
    return a, b, c, nil
end

--- Map.dbc id of the current map: ClassicAPI GetInstanceInfo, else nil.
function Ursol:CurrentMapId()
    if GetInstanceInfo then
        local ok, _, _, _, _, _, _, _, instanceID = pcall(GetInstanceInfo)
        if ok and instanceID then return instanceID end
    end
    return nil
end

-- =============================================================================
-- Client capabilities: every line type runs only when the client provides what
-- it needs. DLLs load before addons, so this is known at load time; it is
-- checked again when logging is enabled.
-- =============================================================================

-- setting -> capability it needs, and what to tell the user when it is missing
local NEEDS = {
    unitState = "fields",
    target = "fields",
    combat = "fields",
    position = "position",
    marks = "marks",
    threat = "client",
}
local MISSING = {
    client = "needs the Ursol client",
    fields = "needs Nampower (GetUnitField)",
    position = "needs ClassicAPI or SuperWoW",
    marks = "needs Nampower or SuperWoW GUIDs",
}

function Ursol:DetectCaps()
    local caps = self.caps
    caps.client = Chronicle_IsUrsolClient()
    self:DetectPositionApi()
    caps.fields = GetUnitField ~= nil
    caps.guid = GetUnitGUID ~= nil or SUPERWOW_VERSION ~= nil
    caps.position = caps.fields and (self.positionApi == "classicapi" or self.positionApi == "superwow")
    caps.marks = GetRaidTargetIndex ~= nil and caps.guid
    self.cfg = nil
end

--- True when the client can produce this line type.
function Ursol:Available(key)
    local need = NEEDS[key]
    return not need or self.caps[need] and true or false
end

--- Text explaining why a line type is unavailable, or nil.
function Ursol:MissingText(key)
    if self:Available(key) then return nil end
    -- positions are written in UNIT_STATE lines, which need Nampower first
    if key == "position" and not self.caps.fields then return MISSING.fields end
    return MISSING[NEEDS[key]]
end

--- Setting on and supported by the client. Positions also need UNIT_STATE.
local function ComputeActive(self, key)
    if not self:Get(key) or not self:Available(key) then return false end
    if key == "position" then return ComputeActive(self, "unitState") end
    return true
end

-- PERF: settings read on every frame / every unit snapshot are resolved once
-- into Ursol.cfg. The cache is dropped whenever a setting is written
-- (ChronicleLog:SetSetting, used by Ursol:Set, the options panel and the slash
-- command), when the capabilities are detected again, and when the saved
-- variables table itself is replaced ("Reset Settings", SavedVariables load).
function Ursol:Cfg()
    local cfg = self.cfg
    local db = ChronicleCompanionDB
    local adv = db and db.advancedLog
    if cfg and cfg.db == db and cfg.adv == adv then return cfg end
    cfg = { db = db, adv = adv }
    for key in pairs(NEEDS) do
        cfg[key] = ComputeActive(self, key)
    end
    cfg.targetInterval = tonumber(self:Get("targetInterval")) or 0.25
    cfg.positionInterval = tonumber(self:Get("positionInterval")) or 1
    cfg.minMove = tonumber(self:Get("positionMinMove")) or 0.5
    cfg.threatInterval = math.max(0.3, tonumber(self:Get("threatInterval")) or 1)
    self.cfg = cfg
    return cfg
end

function Ursol:InvalidateSettings()
    self.cfg = nil
end

function Ursol:Active(key)
    local value = self:Cfg()[key]
    if value == nil then return ComputeActive(self, key) end
    return value
end

local originalSetSetting = ChronicleLog.SetSetting
function ChronicleLog:SetSetting(key, value)
    Ursol.cfg = nil
    return originalSetSetting(self, key, value)
end

-- Round(value, 1) of the original code: floor(value * 10 + 0.5) / 10
local function Round1(value)
    return floor(value * 10 + 0.5) / 10
end

function Ursol:ThreatQueryActive()
    if not self:Available("threat") then return false end
    local mode = self:Get("threatQuery")
    if mode == "on" then return true end
    if mode == "off" then return false end
    -- auto: let TWThreat / pfUI-ThreatPlates do the querying, we only listen
    if TWT and TWT.UDTS then return false end
    if pfUI and pfUI.threatplates then return false end
    -- and stop asking a server that never answers (no TWThreat API)
    if not self.threatServer and self.threatUnanswered >= MAX_UNANSWERED_QUERIES then
        return false
    end
    return true
end

--- Threat API state for the panel and /chronicle ursol.
function Ursol:ThreatServerText()
    if self.threatServer then return "server answers" end
    if self.threatUnanswered >= MAX_UNANSWERED_QUERIES then return "no server answer, requests stopped" end
    return "not seen yet"
end

-- =============================================================================
-- Hostile unit tracking (fed by every combat event through CheckUnit)
-- =============================================================================

local originalCheckUnit = ChronicleLog.CheckUnit
local time = time
function ChronicleLog:CheckUnit(guid)
    if not guid then return end
    if strsub(guid, 1, 5) == "0xF13" then
        Ursol.hostiles[guid] = GetTime()
    end
    -- PERF: fast path of the original CheckUnit (units.lua) for the common case,
    -- a unit already logged and not stale: same test, one call less per GUID
    local units = self.units
    local lastLogged = units.logged[guid]
    if lastLogged and (time() - lastLogged) < units.staleTimeout then
        return
    end
    return originalCheckUnit(self, guid)
end

function Ursol:IsTracked(guid)
    local seen = self.hostiles[guid]
    return seen and (GetTime() - seen) < HOSTILE_TTL
end

function Ursol:Cleanup(now)
    for guid, seen in pairs(self.hostiles) do
        if now - seen > HOSTILE_TTL then
            self.hostiles[guid] = nil
            self.lastTarget[guid] = nil
            self.lastData[guid] = nil
        end
    end
    for guid, data in pairs(self.lastThreat) do
        if now - data.time > 30 then self.lastThreat[guid] = nil end
    end
    for guid, data in pairs(self.fullThreat) do
        if now - data.time > 30 then self.fullThreat[guid] = nil end
    end
    -- in-combat units not seen for a minute (out of range, gone): forget them
    -- without writing anything, we do not know how their fight ended
    for guid, seen in pairs(self.inCombat) do
        if now - seen > 60 then self.inCombat[guid] = nil end
    end
end

function Ursol:Reset()
    self.hostiles = {}
    self.lastData = {}
    self.dirty = {}
    self.lastTarget = {}
    self.inCombat = {}
    self.marks = {}
    self.missingMarks = {}
    self.markScanAt = nil
    self.lastThreat = {}
    self.fullThreat = {}
end

-- =============================================================================
-- Session state: client APIs and map id are written by core.lua in HEADER
-- (superWowVersion, classicApi, threatMode) and ZONE_INFO (mapId)
-- =============================================================================

function Ursol:WriteInfo()
    self:DetectCaps()
    self.mapId = self:CurrentMapId()
end

local originalWriteZoneInfo = ChronicleLog.WriteZoneInfo
function ChronicleLog:WriteZoneInfo(force)
    originalWriteZoneInfo(self, force)
    if self:IsEnabled() then
        Ursol:Reset()
        Ursol:WriteInfo()
    end
end

local originalEnable = ChronicleLog.Enable
function ChronicleLog:Enable()
    local wasEnabled = self.enabled
    originalEnable(self)
    if not wasEnabled and self.enabled then
        Ursol:Reset()
        Ursol:WriteInfo()
        Ursol:ScanMarks()
    end
end

-- =============================================================================
-- UNIT_STATE: health, power and position of a unit on one line
--   ts|UNIT_STATE|guid|hp|maxHp|power|maxPower|powerType|mapId|x|y|z
-- Written right away on Nampower *_GUID events (health / mana / rage / energy
-- change); the polls (hostile units, positions) mark units "dirty" and write
-- them once at the end of the frame. A line is written only if something
-- changed (position: more than positionMinMove yards).
-- =============================================================================

-- power type -> unit field holding the current value / max, and a divisor
-- (rage is stored x10 in the unit field: 1000 = 100 rage)
local POWER_FIELDS = {
    [0] = { "power1", "maxPower1", 1 },   -- mana
    [1] = { "power2", "maxPower2", 10 },  -- rage
    [2] = { "power3", "maxPower3", 1 },   -- focus (hunter pets)
    [3] = { "power4", "maxPower4", 1 },   -- energy
    [4] = { "power5", "maxPower5", 1 },   -- happiness (hunter pets)
}

--- Power type from bytes0 (byte 3), falls back to UnitPowerType.
local function PowerTypeOf(unit)
    local bytes0 = SafeField(unit, "bytes0")
    if bytes0 then
        return mod(floor(bytes0 / 16777216), 256)
    end
    if UnitPowerType then
        local ok, pt = pcall(UnitPowerType, unit)
        if ok then return pt end
    end
    return nil
end

function Ursol:MarkDirty(guid, unit)
    if ValidGuid(guid) then
        self.dirty[guid] = unit or guid
    end
end

-- PERF (local change): the snapshot is taken into one reused scratch table; a
-- unit's lastData table is only created/updated when something changed.
local scratch = {}

function Ursol:Snapshot(guid, unit)
    local hp = SafeField(unit, "health")
    if not hp then return nil end
    local data = scratch
    data.hp = hp
    data.maxHp = SafeField(unit, "maxHealth") or ""
    data.powerType, data.power, data.maxPower = nil, nil, nil
    data.x, data.y, data.z, data.map = nil, nil, nil, nil

    local pt = PowerTypeOf(unit)
    local spec = pt and POWER_FIELDS[pt]
    if spec then
        local value, max = SafeField(unit, spec[1]), SafeField(unit, spec[2])
        if value then
            local div = spec[3]
            data.powerType = pt
            data.power = floor(value / div)
            data.maxPower = max and floor(max / div) or ""
        end
    end

    if self:Cfg().position then
        local x, y, z, mapId = self:Position(unit)
        if x then
            data.x, data.y, data.z = Round1(x), Round1(y), Round1(z)
            data.map = mapId
        end
    end
    if not data.map then data.map = self.mapId end
    return data
end

function Ursol:Changed(old, new)
    if not old then return true end
    if old.hp ~= new.hp or old.maxHp ~= new.maxHp or old.power ~= new.power
        or old.maxPower ~= new.maxPower or old.powerType ~= new.powerType or old.map ~= new.map then
        return true
    end
    local nx, ox = new.x, old.x
    if nx and not ox then return true end
    if nx and ox then
        local minMove = self:Cfg().minMove
        local dx, dy, dz = nx - ox, new.y - old.y, new.z - old.z
        if (dx * dx + dy * dy + dz * dz) >= minMove * minMove then return true end
    end
    return false
end

--- Takes a snapshot of one unit and writes UNIT_STATE if anything changed.
function Ursol:WriteUnitState(guid, unit)
    local data = self:Snapshot(guid, unit)
    if not data then return end
    local old = self.lastData[guid]
    if not self:Changed(old, data) then return end
    -- keep a copy of the scratch snapshot (reusing the unit's previous table)
    local keep = old or {}
    keep.hp, keep.maxHp, keep.powerType, keep.power, keep.maxPower =
        data.hp, data.maxHp, data.powerType, data.power, data.maxPower
    keep.x, keep.y, keep.z, keep.map = data.x, data.y, data.z, data.map
    self.lastData[guid] = keep
    data = keep
    ChronicleLog:CheckUnit(guid)
    ChronicleLog:Write10("UNIT_STATE", guid, data.hp, data.maxHp,
        data.power or "", data.maxPower or "", data.powerType or "",
        data.map or "", data.x or "", data.y or "", data.z or "")
end

--- Writes the units marked by the polls (at most one line per unit per frame).
function Ursol:FlushDirty()
    for guid, unit in pairs(self.dirty) do
        self:WriteUnitState(guid, unit)
        self.dirty[guid] = nil
    end
end

local function IsGrouped(isPlayer, isPet, partyIndex, raidIndex)
    return isPlayer == 1 or isPet == 1
        or (tonumber(partyIndex) or 0) > 0
        or (tonumber(raidIndex) or 0) > 0
end

function Ursol:OnUnitEvent(guid, isPlayer, isPet, partyIndex, raidIndex)
    if not self:Cfg().unitState or not ValidGuid(guid) then return end
    if IsGrouped(isPlayer, isPet, partyIndex, raidIndex) or self:IsTracked(guid) then
        -- written right away so the timestamp is the one of the event
        self:WriteUnitState(guid, guid)
    end
end

function ChronicleLog:UNIT_HEALTH_GUID(guid, isPlayer, isTarget, isMouseover, isPet, partyIndex, raidIndex)
    Ursol:OnUnitEvent(guid, isPlayer, isPet, partyIndex, raidIndex)
end

function ChronicleLog:UNIT_MANA_GUID(guid, isPlayer, isTarget, isMouseover, isPet, partyIndex, raidIndex)
    Ursol:OnUnitEvent(guid, isPlayer, isPet, partyIndex, raidIndex)
end

function ChronicleLog:UNIT_RAGE_GUID(guid, isPlayer, isTarget, isMouseover, isPet, partyIndex, raidIndex)
    Ursol:OnUnitEvent(guid, isPlayer, isPet, partyIndex, raidIndex)
end

function ChronicleLog:UNIT_ENERGY_GUID(guid, isPlayer, isTarget, isMouseover, isPet, partyIndex, raidIndex)
    Ursol:OnUnitEvent(guid, isPlayer, isPet, partyIndex, raidIndex)
end

-- =============================================================================
-- UNIT_COMBAT: a hostile unit enters (1) or leaves (0) combat
--   ts|UNIT_COMBAT|guid|1|0
-- From the "in combat" bit of the unit flags (UNIT_FLAG_IN_COMBAT, 0x80000),
-- read on Nampower UNIT_FLAGS_GUID and during the hostile poll. A unit that
-- leaves combat alive (no DEATH line) is a reset / evade: its health goes back
-- to max and it walks back to its spawn (see UNIT_STATE).
-- =============================================================================

local UNIT_FLAG_IN_COMBAT = 524288 -- 0x80000

local function HasCombatFlag(flags)
    flags = tonumber(flags)
    if not flags then return nil end
    if flags < 0 then flags = flags + 4294967296 end -- read as a signed int32
    return math.mod(math.floor(flags / UNIT_FLAG_IN_COMBAT), 2) == 1
end

--- Checks one creature's combat flag and writes UNIT_COMBAT on a change.
--- Units only seen out of combat are not remembered, so idle mobs cost nothing.
function Ursol:CheckCombat(guid)
    if not IsCreature(guid) then return end
    local inCombat = HasCombatFlag(SafeField(guid, "flags"))
    if inCombat == nil then return end -- out of range / gone
    local was = self.inCombat[guid]
    if inCombat then
        if not was then
            ChronicleLog:CheckUnit(guid)
            ChronicleLog:Write2("UNIT_COMBAT", guid, 1)
        end
        self.inCombat[guid] = GetTime()
    elseif was then
        self.inCombat[guid] = nil
        ChronicleLog:Write2("UNIT_COMBAT", guid, 0)
    end
end

function ChronicleLog:UNIT_FLAGS_GUID(guid)
    if Ursol:Cfg().combat and ValidGuid(guid) then
        Ursol:CheckCombat(guid)
    end
end

-- =============================================================================
-- UNIT_TARGET (polled: 1.12 has no event for another unit's target change)
-- =============================================================================

function Ursol:PollTargets()
    local count = 0
    -- PERF: settings do not change during the loop
    local cfg = self:Cfg()
    local doState, doCombat, doTarget = cfg.unitState, cfg.combat, cfg.target
    local dirty, lastTarget = self.dirty, self.lastTarget
    -- `seen` is the value IsTracked() reads: CheckCombat only updates the
    -- entry of the unit being polled, after this test
    for guid, seen in pairs(self.hostiles) do
        if (GetTime() - seen) < HOSTILE_TTL then
            count = count + 1
            if count > MAX_POLL_UNITS then return end
            -- health / power too: the *_GUID events may only fire for units bound
            -- to a token; the snapshot is written only if something changed
            if doState and ValidGuid(guid) then dirty[guid] = guid end
            -- combat flag too: UNIT_FLAGS_GUID may only fire for units bound to a token
            if doCombat then self:CheckCombat(guid) end
            -- (the target field is only needed for UNIT_TARGET)
            local target = doTarget and SafeField(guid, "target")
            if not ValidGuid(target) then target = "" end
            if doTarget and lastTarget[guid] ~= target then
                -- nil means the unit is out of range / gone: keep the last known value
                if SafeField(guid, "health") then
                    lastTarget[guid] = target
                    ChronicleLog:Write2("UNIT_TARGET", guid, target)
                end
            end
        end
    end
end

-- =============================================================================
-- Position poll (only while the player is in combat): marks units dirty, the
-- UNIT_STATE snapshot is written if they moved more than positionMinMove
-- =============================================================================

function Ursol:PollPositions()
    if not self:Cfg().position then return end
    local dirty = self.dirty
    local tokens = GroupTokens()
    for i = 1, table.getn(tokens) do
        local unit = tokens[i]
        local guid = GuidOf(unit)
        if guid then dirty[guid] = unit end
    end
    local count = 0
    for guid, seen in pairs(self.hostiles) do
        if (GetTime() - seen) < HOSTILE_TTL then
            count = count + 1
            if count > MAX_POLL_UNITS then return end
            if ValidGuid(guid) then dirty[guid] = guid end
        end
    end
end

-- =============================================================================
-- RAID_MARK
-- =============================================================================

-- PERF (local change): mark tokens built once and a reused `used` table (only
-- looked up, never iterated). `current` stays a new table: its pairs() order
-- decides the order of the RAID_MARK lines, and a reused table would change it.
local MARK_TOKENS = {}
for i = 1, 8 do MARK_TOKENS[i] = "mark" .. i end
local usedMarks = {}

function Ursol:ScanMarks()
    if not self:Active("marks") or not ChronicleLog:IsEnabled() then return end
    local current = {}
    -- markN tokens (SuperWoW / ClassicAPI)
    for i = 1, 8 do
        local guid = GuidOf(MARK_TOKENS[i])
        if guid then current[guid] = i end
    end
    -- plain 1.12 fallback: group members and their targets
    local tokens = GroupTokens()
    for i = 1, table.getn(tokens) do
        local unit = tokens[i]
        for j = 1, 2 do
            local guid = GuidOf(unit)
            if guid and not current[guid] then
                local ok, index = pcall(GetRaidTargetIndex, unit)
                if ok and index then current[guid] = index end
            end
            unit = RAID_TARGET_TOKENS[unit] or (unit .. "target")
        end
    end
    local used = usedMarks
    for guid, index in pairs(current) do
        used[index] = guid
        self.missingMarks[guid] = nil
        if self.marks[guid] ~= index then
            ChronicleLog:CheckUnit(guid)
            ChronicleLog:Write2("RAID_MARK", guid, index)
        end
    end
    -- A unit can briefly drop out of a scan (seen in game: set / removed / set
    -- within the same millisecond). A removal is written when the icon is now on
    -- another unit, or when the unit is missing from two scans in a row.
    for guid, index in pairs(self.marks) do
        if not current[guid] then
            local misses = (self.missingMarks[guid] or 0) + 1
            if (used[index] and used[index] ~= guid) or misses >= 2 then
                self.missingMarks[guid] = nil
                ChronicleLog:Write2("RAID_MARK", guid, 0)
            else
                self.missingMarks[guid] = misses
                current[guid] = index
            end
        end
    end
    for index in pairs(used) do used[index] = nil end
    self.marks = current
end

-- RAID_TARGET_UPDATE comes in bursts: one scan 0.3 s after the last one
function ChronicleLog:RAID_TARGET_UPDATE()
    Ursol.markScanAt = GetTime() + 0.3
end

-- =============================================================================
-- THREAT (TWThreat server API, also relayed by TWThreat / pfUI-ThreatPlates)
-- =============================================================================

--- Rounds the percentage (4th field of every entry) of a threat list to one
--- decimal: "Koniz:1:157:100.000000:0;" -> "Koniz:1:157:100:0;".
--- Works for TWTv4 / TWTRelayV2 (name:tank:threat:perc:melee) and
--- TMTv1 / PFTPTankV1 (creature:guid:player:perc) lists.
-- PERF: two reused tables (indexed with counters) instead of one table per
-- entry plus one per list; called for every threat table received or relayed
local threatOut = {}

-- PERF (local change): only the percentage field is cut out and replaced; the
-- rest of the list is copied as whole spans between the replaced fields. The
-- previous version split every entry into one string per field, joined each
-- entry again, then joined the entries (~8 strings per entry). Output is the
-- same, byte for byte; a list with nothing to round is returned as it is.
local function RoundThreatList(list)
    local out = threatOut
    local no = 0
    local copied = 1 -- first character of `list` not yet in `out`
    local from = 1
    local len = strlen(list)
    while from <= len do
        local sep = strfind(list, ";", from, true)
        local stop = (sep or (len + 1)) - 1 -- last character of this entry
        -- the 4th field starts after the 3rd ":" of the entry
        local c = from - 1
        for k = 1, 3 do
            c = strfind(list, ":", c + 1, true)
            if not c or c > stop then
                c = nil
                break
            end
        end
        if c then
            local fend = strfind(list, ":", c + 1, true)
            if not fend or fend > stop then fend = stop + 1 end
            local field = strsub(list, c + 1, fend - 1)
            local perc = tonumber(field)
            if perc then
                local rounded = tostring(floor(perc * 10 + 0.5) / 10)
                if rounded ~= field then
                    no = no + 1
                    out[no] = strsub(list, copied, c)
                    no = no + 1
                    out[no] = rounded
                    copied = fend
                end
            end
        end
        if not sep then break end
        from = sep + 1
    end
    if no == 0 then return list end
    no = no + 1
    out[no] = strsub(list, copied)
    local result = table.concat(out, "", 1, no)
    for i = 1, no do out[i] = nil end
    return result
end
Ursol.RoundThreatList = RoundThreatList

-- seconds a longer "self" threat table hides shorter ones for the same mob
local FULL_THREAT_KEEP = 1.5

--- Number of non-empty entries of a ";"-separated threat list.
local function CountThreatEntries(list)
    local count, from = 0, 1
    local len = strlen(list)
    while from <= len do
        local sep = strfind(list, ";", from, true)
        local stop = sep or (len + 1)
        if stop > from then count = count + 1 end
        if not sep then break end
        from = sep + 1
    end
    return count
end
Ursol.CountThreatEntries = CountThreatEntries

function Ursol:WriteThreat(mobGuid, mobName, source, list)
    if not list or list == "" then return end
    list = RoundThreatList(list)
    local key = mobGuid ~= "" and mobGuid or ("name:" .. (mobName or ""))
    local now = GetTime()
    local last = self.lastThreat[key]
    -- several addons can receive / relay the same table within the same second
    if last and last.list == list and (now - last.time) < 1.5 then return end
    -- The server answers every request sent by this client: this addon's
    -- (limit=threatLimit) but also TWThreat's / pfUI-ThreatPlates' smaller
    -- ones (often 4 players). A shorter server answer that arrives less than
    -- FULL_THREAT_KEEP seconds after a longer one for the same mob is not
    -- written. This favors table coverage but can discard newer values in
    -- shorter answers within that window.
    local count = CountThreatEntries(list)
    if source == "self" then
        local full = self.fullThreat[key]
        if full and count < full.count and (now - full.time) < FULL_THREAT_KEEP then return end
        if not full then
            full = {}
            self.fullThreat[key] = full
        end
        full.count, full.time = count, now
    end
    -- PERF (local change): the mob's entry is updated in place (was a new table per line)
    if last then
        last.list, last.time = list, now
    else
        self.lastThreat[key] = { list = list, time = now }
    end
    if mobGuid ~= "" then ChronicleLog:CheckUnit(mobGuid) end
    ChronicleLog:Write4("THREAT", mobGuid, mobName or "", source, list)
end

--- Server answer to a TWT_UDTSv4[_TM] request sent by this client (any addon).
--- The table belongs to the mob this client currently targets.
function Ursol:HandleServerThreat(message)
    self.threatServer = true
    self.threatUnanswered = 0
    local threatPart, tankPart = message, nil
    local split = strfind(message, "#", 1, true)
    if split then
        threatPart = strsub(message, 1, split - 1)
        tankPart = strsub(message, split + 1)
    end

    local _, e = strfind(threatPart, THREAT_API, 1, true)
    if e then
        local mobGuid = GuidOf("target") or ""
        self:WriteThreat(mobGuid, UnitName("target"), "self", strsub(threatPart, e + 1))
    end

    if tankPart then
        local _, te = strfind(tankPart, TANKMODE_API, 1, true)
        if te then
            local list = strsub(tankPart, te + 1)
            if list ~= "" then
                ChronicleLog:Write2("THREAT_TANK", "self", RoundThreatList(list))
            end
        end
    end
end

-- PERF (local change): "relay:<sender>" built once per sender (a raid has at
-- most 40 of them) instead of once per relayed table
local relaySources = {}
local function RelaySource(sender)
    local source = relaySources[sender]
    if not source then
        source = "relay:" .. sender
        relaySources[sender] = source
    end
    return source
end

--- TWTRelayV2:<mob>#name:tank:threat:perc:melee;...   (mob = the sender's target)
function Ursol:HandleRelay(message, sender)
    self.threatServer = true -- a group member got an answer: the server has the API
    local body = strsub(message, strlen(RELAY_API) + 1)
    local sep = strfind(body, "#", 1, true)
    if not sep then return end
    local mobName = strsub(body, 1, sep - 1)
    local mobGuid = ""
    local unit = UnitTokenByName(sender)
    if unit then
        -- PERF (local change): prebuilt "raidNtarget" tokens
        local targetUnit = RAID_TARGET_TOKENS[unit] or (unit .. "target")
        if UnitName(targetUnit) == mobName then
            mobGuid = GuidOf(targetUnit) or ""
        end
    end
    self:WriteThreat(mobGuid, mobName, RelaySource(sender), strsub(body, sep + 1))
end

-- PERF: "message starts with X" tested with an anchored find instead of
-- building the prefix substring of every addon message (these two prefixes
-- contain no pattern magic characters)
local RELAY_PREFIX = "^" .. RELAY_API
local TANKSHARE_PREFIX = "^" .. TANKSHARE_API

local originalChatMsgAddon = ChronicleLog.CHAT_MSG_ADDON
function ChronicleLog:CHAT_MSG_ADDON(prefix, message, channel, sender)
    if message and Ursol:Cfg().threat then
        if strfind(message, THREAT_API, 1, true) then
            Ursol:HandleServerThreat(message)
            return
        end
        if prefix == "TWT" and sender ~= UnitName("player") then
            if strfind(message, RELAY_PREFIX) then
                Ursol:HandleRelay(message, sender)
                return
            end
            if strfind(message, TANKSHARE_PREFIX) then
                local list = strsub(message, strlen(TANKSHARE_API) + 1)
                if list ~= "" then
                    self:Write2("THREAT_TANK", RelaySource(sender or ""), RoundThreatList(list))
                end
                return
            end
        end
    end
    if originalChatMsgAddon then
        return originalChatMsgAddon(self, prefix, message, channel, sender)
    end
end

local queryLimit, queryText = nil, nil

function Ursol:QueryThreat()
    local channel = GroupChannel()
    if not channel then return end
    if not SendAddonMessage then return end
    if not UnitExists("target") or UnitIsPlayer("target") or not UnitCanAttack("player", "target") then return end
    local limit = tonumber(self:Get("threatLimit")) or 10
    if limit ~= queryLimit then
        queryLimit = limit
        queryText = "limit=" .. limit
    end
    self.querying = true
    SendAddonMessage(UDTS_TM, queryText, channel)
    self.querying = nil
    if not self.threatServer then
        self.threatUnanswered = self.threatUnanswered + 1
    end
end

-- =============================================================================
-- Threat debug capture: /chronicle threatdebug [probe]
-- Temporary, opt-in. For DEBUG_SECONDS it sends threat requests with
-- different limits once per second (in a group, targeting an attackable mob)
-- and records every addon message received and every threat request sent by
-- any addon, raw, into CustomData\Chronicle_ThreatDebug_<Name>.txt.
-- Goal: find out why the server answers never have more than 10 players
-- (server cap? messages split in several parts?).
-- =============================================================================

local DEBUG_SECONDS = 30
local DEBUG_MAX_BYTES = 1024 * 1024 -- bound retained raw addon traffic per capture
local DEBUG_LIMITS = { 40, 5, 20, 11, 40, 10 }
-- "probe": also a few guesses at a paging parameter (one each, in turn)
local DEBUG_PROBES = { "limit=40;offset=10", "limit=40 offset=10", "limit=40&offset=10",
    "offset=10", "limit=40;page=2", "start=10" }

local function DebugEscape(text)
    text = string.gsub(tostring(text or ""), "\\", "\\\\")
    text = string.gsub(text, "\r", "\\r")
    text = string.gsub(text, "\t", "\\t")
    text = string.gsub(text, "\n", "\\n")
    return text
end

function Ursol:DebugLine(text)
    local d = self.debug
    if not d then return end
    local t = math.floor((GetTime() - d.start) * 1000)
    local line = t .. "\t" .. text
    if d.bytes + strlen(line) + 1 > DEBUG_MAX_BYTES then
        self:ThreatDebugStop()
        Chronicle:Print("Threat debug stopped at the 1 MiB capture limit.")
        return false
    end
    d.bytes = d.bytes + strlen(line) + 1
    table.insert(d.lines, line)
    return true
end

function Ursol:HookSendForDebug()
    if self.debugSendWrapper or not SendAddonMessage then return end
    local original = SendAddonMessage
    local wrapper
    wrapper = function(prefix, text, channel, target)
        if Ursol.debug and prefix and strfind(prefix, "^TWT_UDTS") then
            local who = "other addon"
            if Ursol.debug.sending then who = "chronicle-debug"
            elseif Ursol.querying then who = "chronicle" end
            Ursol:DebugLine("SEND\t" .. DebugEscape(prefix) .. "\t" .. DebugEscape(channel)
                .. "\t" .. DebugEscape(text) .. "\t" .. who)
        end
        return original(prefix, text, channel, target)
    end
    self.debugSendOriginal, self.debugSendWrapper = original, wrapper
    SendAddonMessage = wrapper
end

function Ursol:ThreatDebugStart(probe)
    if self.debug then
        Chronicle:Print("Threat debug already running, /chronicle threatdebug stop to end it.")
        return
    end
    if not WriteCustomFile or not ChronicleFile or not ChronicleFile.AppendToFile then
        Chronicle:Print("Threat debug needs Nampower WriteCustomFile; capture not started.")
        return
    end
    local name = UnitName("player") or "Unknown"
    self.debug = {
        start = GetTime(), lines = {}, bytes = 0, nextSend = 0, sends = 0, probe = probe,
        file = "Chronicle_ThreatDebug_" .. name .. ".txt",
        answers = 0, maxEntries = 0, maxLen = 0, followups = 0, lastAnswer = nil,
    }
    self:HookSendForDebug()
    local d = self.debug
    table.insert(d.lines, "=== Chronicle threat debug " .. date("%Y-%m-%d %H:%M:%S")
        .. " | " .. (GetRealZoneText() or "") .. " | group=" .. tostring(GroupChannel())
        .. " | probe=" .. tostring(probe and true or false))
    table.insert(d.lines, "# ms\tRECV\tprefix\tchannel\tsender\tlength\tentries\tmessage"
        .. "  /  ms\tSEND\tprefix\tchannel\tmessage\twho")
    if not d.frame then
        d.frame = self.debugFrame or CreateFrame("Frame")
        self.debugFrame = d.frame
    end
    d.frame:RegisterEvent("CHAT_MSG_ADDON")
    d.frame:SetScript("OnEvent", function()
        Ursol:DebugReceive(arg1, arg2, arg3, arg4)
    end)
    d.frame:SetScript("OnUpdate", function()
        Ursol:DebugTick()
    end)
    Chronicle:Print("Threat debug: recording for " .. DEBUG_SECONDS .. " s. Stay in a group fight and target the mob."
        .. " Dump: CustomData\\" .. d.file)
    Chronicle:Print("Privacy: captures ALL received addon messages, including unrelated/private payloads. "
        .. "Appends to a local file with no automatic deletion; inspect before sharing and delete manually.")
    if not GroupChannel() then
        Chronicle:Print("|cffff6060Not in a group: the server only answers threat requests sent to the raid/party.|r")
    end
end

function Ursol:DebugReceive(prefix, message, channel, sender)
    local d = self.debug
    if not d or not message then return end
    local now = GetTime()
    local len = strlen(message)
    local entries = ""
    local _, e = strfind(message, THREAT_API, 1, true)
    if e then
        local threatPart = strsub(message, e + 1)
        local split = strfind(threatPart, "#", 1, true)
        if split then threatPart = strsub(threatPart, 1, split - 1) end
        local _, n = string.gsub(threatPart, "[^;]+", "")
        entries = n
        d.answers = d.answers + 1
        if n > d.maxEntries then d.maxEntries = n end
        if len > d.maxLen then d.maxLen = len end
        d.lastAnswer = { time = now, prefix = prefix, sender = sender }
    elseif d.lastAnswer and d.lastAnswer.prefix == prefix and d.lastAnswer.sender == sender
        and (now - d.lastAnswer.time) < 0.5 then
        -- same prefix / sender right after an answer, without "TWTv4=": a second part?
        entries = "FOLLOWUP?"
        d.followups = d.followups + 1
    end
    self:DebugLine("RECV\t" .. DebugEscape(prefix) .. "\t" .. DebugEscape(channel) .. "\t" .. DebugEscape(sender)
        .. "\t" .. len .. "\t" .. entries .. "\t" .. DebugEscape(message))
end

function Ursol:DebugTick()
    local d = self.debug
    if not d then return end
    local now = GetTime()
    if now - d.start >= DEBUG_SECONDS then
        self:ThreatDebugStop()
        return
    end
    if now < d.nextSend then return end
    d.nextSend = now + 1
    local channel = GroupChannel()
    if not channel or not SendAddonMessage then return end
    if not UnitExists("target") or UnitIsPlayer("target") or not UnitCanAttack("player", "target") then return end
    d.sends = d.sends + 1
    local text
    if d.probe and math.mod(d.sends, 2) == 0 then
        text = DEBUG_PROBES[math.mod(d.sends / 2 - 1, table.getn(DEBUG_PROBES)) + 1]
    else
        text = "limit=" .. DEBUG_LIMITS[math.mod(d.sends - 1, table.getn(DEBUG_LIMITS)) + 1]
    end
    if not self:DebugLine("TARGET\t" .. DebugEscape(UnitName("target")) .. "\t" .. tostring(GuidOf("target"))) then return end
    d.sending = true
    SendAddonMessage(UDTS_TM, text, channel)
    d.sending = nil
end

function Ursol:ThreatDebugStop()
    local d = self.debug
    if not d then
        Chronicle:Print("Threat debug is not running.")
        return
    end
    self.debug = nil
    -- Do not overwrite another addon's later hook. A retained wrapper is inert
    -- outside captures and reused, rather than stacking another wrapper.
    if SendAddonMessage == self.debugSendWrapper then
        SendAddonMessage = self.debugSendOriginal
        self.debugSendOriginal, self.debugSendWrapper = nil, nil
    end
    d.frame:UnregisterEvent("CHAT_MSG_ADDON")
    d.frame:SetScript("OnEvent", nil)
    d.frame:SetScript("OnUpdate", nil)
    local summary = "summary: requests sent " .. d.sends .. ", threat answers " .. d.answers
        .. ", most players in one answer " .. d.maxEntries .. ", longest answer " .. d.maxLen
        .. " chars, possible second parts " .. d.followups
    table.insert(d.lines, "# " .. summary)
    local ok, err = ChronicleFile:AppendToFile(d.file, table.concat(d.lines, "\n") .. "\n")
    if ok then
        Chronicle:Print("Threat debug " .. summary .. ". Written to CustomData\\" .. d.file)
    else
        Chronicle:Print("Threat debug: could not write " .. d.file .. ": " .. tostring(err))
    end
end

function Ursol:ThreatDebug(arg)
    arg = strlower(arg or "")
    if arg == "stop" then
        self:ThreatDebugStop()
    elseif arg == "" or arg == "probe" then
        self:ThreatDebugStart(arg == "probe")
    else
        Chronicle:Print("/chronicle threatdebug [probe|stop]")
    end
end

-- =============================================================================
-- Polling frame
-- =============================================================================

-- PERF (local change): every job below runs on a timer (0.25 s targets, 1 s
-- positions and threat, 5 s marks and cleanup), and the dirty units are only
-- filled by those polls. The frame computes when the next job is due and
-- returns at once until then; it also wakes up when the player enters or
-- leaves combat, when a mark scan is scheduled (RAID_TARGET_UPDATE) and when
-- settings cache identity or threat-query availability changes. Comparing the
-- cache object also catches DB replacement and a cache rebuilt before OnUpdate.
-- Jobs run on the same frame as before.
local nextDue, dueCombat, dueCfg, dueQueryActive = 0, nil, nil, nil

local function UpdateNextDue(now, inCombat, cfg)
    local due = Ursol.lastCleanup + 5
    if cfg.target or cfg.combat then
        local t = Ursol.lastTargetPoll + cfg.targetInterval
        if t < due then due = t end
    end
    if inCombat then
        if cfg.position then
            local t = Ursol.lastPosPoll + cfg.positionInterval
            if t < due then due = t end
        end
        if cfg.marks then
            local t = Ursol.lastMarkPoll + 5
            if t < due then due = t end
        end
        if cfg.threat and Ursol:ThreatQueryActive() then
            local t = Ursol.lastQuery + cfg.threatInterval
            if t < due then due = t end
        end
    end
    -- A job still due (including cleanup at the strict >5 boundary) must wake
    -- on the very next frame, even for sub-millisecond frame deltas. Check
    -- external query availability every frame; otherwise wake every 0.25 s at most.
    if due <= now then due = now end
    if due > now + 0.25 then due = now + 0.25 end
    nextDue, dueCombat = due, inCombat
    dueCfg, dueQueryActive = cfg, Ursol:ThreatQueryActive()
end

Ursol.frame = CreateFrame("Frame", "ChronicleUrsolFrame")
Ursol.frame:SetScript("OnUpdate", function()
    if not ChronicleLog.enabled then return end
    local now = GetTime()
    local inCombat = UnitAffectingCombat("player")
    local cfg = Ursol:Cfg()
    if now < nextDue and inCombat == dueCombat and not Ursol.markScanAt
        and cfg == dueCfg and Ursol:ThreatQueryActive() == dueQueryActive
        and next(Ursol.dirty) == nil then
        return
    end

    if now - Ursol.lastCleanup > 5 then
        Ursol.lastCleanup = now
        Ursol:Cleanup(now)
    end

    cfg = Ursol:Cfg()
    if (cfg.target or cfg.combat) and now - Ursol.lastTargetPoll >= cfg.targetInterval then
        Ursol.lastTargetPoll = now
        Ursol:PollTargets()
    end

    if inCombat and cfg.position and now - Ursol.lastPosPoll >= cfg.positionInterval then
        Ursol.lastPosPoll = now
        Ursol:PollPositions()
    end

    -- RAID_TARGET_UPDATE has no payload and can fire before units are known
    if Ursol.markScanAt and now >= Ursol.markScanAt then
        Ursol.markScanAt = nil
        Ursol.lastMarkPoll = now
        Ursol:ScanMarks()
    end
    -- (the scans above may have dropped the cache: settings are read again)
    cfg = Ursol:Cfg()
    if inCombat and cfg.marks and now - Ursol.lastMarkPoll >= 5 then
        Ursol.lastMarkPoll = now
        Ursol:ScanMarks()
    end

    cfg = Ursol:Cfg()
    if inCombat and cfg.threat and Ursol:ThreatQueryActive()
        and now - Ursol.lastQuery >= cfg.threatInterval then
        Ursol.lastQuery = now
        Ursol:QueryThreat()
    end

    if Ursol:Cfg().unitState then
        Ursol.freshDirty = nil
        Ursol:FlushDirty()
    elseif Ursol.dirty ~= Ursol.freshDirty then
        -- PERF: the original replaced the table on every frame while UNIT_STATE
        -- is off; nothing is added to it meanwhile, so one fresh table is enough
        -- (a fresh table keeps the same pairs() order as before once it is on again)
        Ursol.dirty = {}
        Ursol.freshDirty = Ursol.dirty
    end

    UpdateNextDue(now, inCombat, Ursol:Cfg())
end)

-- New events (registered by ChronicleLog:Enable with the rest), only those the
-- client can use
Ursol:DetectCaps()
if Ursol.caps.fields then
    table.insert(ChronicleLog.events, "UNIT_HEALTH_GUID")
    table.insert(ChronicleLog.events, "UNIT_MANA_GUID")
    table.insert(ChronicleLog.events, "UNIT_RAGE_GUID")
    table.insert(ChronicleLog.events, "UNIT_ENERGY_GUID")
    table.insert(ChronicleLog.events, "UNIT_FLAGS_GUID")
end
if Ursol.caps.marks then
    table.insert(ChronicleLog.events, "RAID_TARGET_UPDATE")
end

-- =============================================================================
-- Slash command: /chronicle ursol [setting] [value]
-- =============================================================================

local BOOL_KEYS = { unitState = true, target = true, combat = true, position = true, marks = true, threat = true }
local NUM_KEYS = { targetInterval = true, positionInterval = true, positionMinMove = true, threatInterval = true, threatLimit = true }

function Ursol:Status()
    self:DetectCaps()
    local threatText = "off (needs the Ursol client)"
    if self:Available("threat") then
        threatText = (self:ThreatQueryActive() and "query" or "listen only")
            .. " (" .. self:ThreatServerText() .. ")"
    end
    Chronicle:Print("Ursol log format v" .. self.formatVersion
        .. " - client: " .. (self.caps.client and "Ursol" or "native 1.12")
        .. ", position API: " .. self.positionApi
        .. ", threat: " .. threatText)
    for key in pairs(DEFAULTS) do
        local missing = self:MissingText(key)
        Chronicle:Print("  " .. key .. " = " .. tostring(self:Get(key))
            .. (missing and (" (off: " .. missing .. ")") or ""))
    end
end

local KEY_BY_LOWER = {}
for key in pairs(DEFAULTS) do KEY_BY_LOWER[strlower(key)] = key end

function Ursol:Slash(key, value)
    if key and key ~= "" then key = KEY_BY_LOWER[strlower(key)] or key end
    if value then value = strlower(value) end
    if not key or key == "" then
        self:Status()
        Chronicle:Print("/chronicle ursol <setting> <value>  (on/off, a number, or auto/on/off for threatQuery)")
        return
    end
    if BOOL_KEYS[key] then
        local new
        if value == "on" or value == "1" or value == "true" then new = true
        elseif value == "off" or value == "0" or value == "false" then new = false
        else new = not self:Get(key) end
        self:Set(key, new)
        Chronicle:Print("ursol " .. key .. " = " .. tostring(new))
    elseif NUM_KEYS[key] and tonumber(value) then
        self:Set(key, tonumber(value))
        Chronicle:Print("ursol " .. key .. " = " .. value)
    elseif key == "threatQuery" and (value == "auto" or value == "on" or value == "off") then
        self:Set(key, value)
        Chronicle:Print("ursol threatQuery = " .. value)
    else
        Chronicle:Print("Unknown ursol setting or value: " .. key .. " " .. (value or ""))
    end
end

-- =============================================================================
-- Options panel: "Extra events" side panel, docked to the right of the
-- ChronicleLog options panel (opened with /clog or /chronicle config)
-- =============================================================================

local UI_TOGGLES = {
    { key = "unitState", label = "Unit state", desc = "UNIT_STATE: health, power" },
    { key = "position", label = "Positions", desc = "x / y / z in UNIT_STATE", parent = "unitState" },
    { key = "target", label = "Mob targets", desc = "UNIT_TARGET: who is tanking" },
    { key = "combat", label = "Mob combat", desc = "UNIT_COMBAT: pulls, resets, evades" },
    { key = "marks", label = "Raid marks", desc = "RAID_MARK" },
    { key = "threat", label = "Threat", desc = "THREAT, THREAT_TANK" },
}
local THREAT_QUERY_NEXT = { auto = "on", on = "off", off = "auto" }

function Ursol:CreateOptions(panel)
    local side = CreateFrame("Frame", "ChronicleUrsolOptions", panel)
    side:SetWidth(230)
    side:SetHeight(panel:GetHeight())
    side:SetPoint("TOPLEFT", panel, "TOPRIGHT", -4, 0)
    side:SetBackdrop({
        bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
        edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
        tile = true, tileSize = 32, edgeSize = 32,
        insets = { left = 11, right = 12, top = 12, bottom = 11 }
    })

    local title = side:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    title:SetPoint("TOP", 0, -18)
    title:SetText("Extra events (Ursol)")

    local subtitle = side:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    subtitle:SetPoint("TOP", title, "BOTTOM", 0, -2)
    subtitle:SetText("Lines Chronicle ignores, for analysis")

    local y = -52
    side.checks = {}
    for i = 1, table.getn(UI_TOGGLES) do
        local t = UI_TOGGLES[i]
        local x = t.parent and 36 or 20
        local check = CreateFrame("CheckButton", "ChronicleUrsolCheck_" .. t.key, side, "UICheckButtonTemplate")
        check:SetPoint("TOPLEFT", x, y)
        getglobal(check:GetName() .. "Text"):SetText(t.label)
        check.key = t.key
        check:SetScript("OnClick", function()
            Ursol:Set(this.key, this:GetChecked() == 1)
            Ursol:RefreshOptions()
        end)
        local desc = side:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
        desc:SetPoint("TOPLEFT", x + 26, y - 20)
        desc:SetText(t.desc)
        check.desc = desc
        check.baseDesc = t.desc
        side.checks[t.key] = check
        y = y - 34
    end

    -- threat requests: auto / on / off
    local queryLabel = side:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
    queryLabel:SetPoint("TOPLEFT", 36, y - 4)
    queryLabel:SetText("Server requests:")
    local queryButton = CreateFrame("Button", "ChronicleUrsolThreatQuery", side, "UIPanelButtonTemplate")
    queryButton:SetWidth(55)
    queryButton:SetHeight(18)
    queryButton:SetPoint("LEFT", queryLabel, "RIGHT", 6, 0)
    queryButton:SetScript("OnClick", function()
        Ursol:Set("threatQuery", THREAT_QUERY_NEXT[Ursol:Get("threatQuery")] or "auto")
        Ursol:RefreshOptions()
    end)
    side.queryButton = queryButton
    local queryDesc = side:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    queryDesc:SetPoint("TOPLEFT", 36, y - 20)
    queryDesc:SetWidth(180)
    queryDesc:SetJustifyH("LEFT")
    side.queryDesc = queryDesc
    y = y - 58

    local help = side:CreateFontString(nil, "ARTWORK", "GameFontDisableSmall")
    help:SetPoint("TOPLEFT", 20, y)
    help:SetWidth(195)
    help:SetJustifyH("LEFT")
    help:SetText("Intervals: /chronicle ursol\nFormat: URSOL_EVENTS.md")

    self.options = side
end

function Ursol:RefreshOptions()
    local side = self.options
    if not side then return end
    self:DetectCaps()

    for key, check in pairs(side.checks) do
        local missing = self:MissingText(key)
        -- positions are part of UNIT_STATE: greyed out when it is off
        local usable = not missing and (key ~= "position" or self:Active("unitState"))
        if usable then
            check:Enable()
            getglobal(check:GetName() .. "Text"):SetTextColor(1, 1, 1)
        else
            check:Disable()
            getglobal(check:GetName() .. "Text"):SetTextColor(0.5, 0.5, 0.5)
        end
        -- a line type the client cannot produce is shown unchecked, with the reason;
        -- the saved setting is kept for when the DLL is back
        check:SetChecked((self:Get(key) and not missing) and 1 or nil)
        if missing then
            check.desc:SetText("|cffff6060" .. missing .. "|r")
        elseif key == "position" then
            check.desc:SetText(check.baseDesc .. " (" .. self.positionApi .. ")")
        else
            check.desc:SetText(check.baseDesc)
        end
    end

    local mode = self:Get("threatQuery")
    side.queryButton:SetText(mode)
    if self:Active("threat") then side.queryButton:Enable() else side.queryButton:Disable() end
    local active = self:ThreatQueryActive()
    if not self.caps.client then
        side.queryDesc:SetText("off: needs the Ursol client")
    elseif mode == "auto" then
        if active then
            side.queryDesc:SetText("auto: no threat addon, this addon asks")
        elseif (TWT and TWT.UDTS) or (pfUI and pfUI.threatplates) then
            side.queryDesc:SetText("auto: TWThreat / ThreatPlates ask, this addon listens")
        else
            side.queryDesc:SetText("auto: no server answer, requests stopped")
        end
    elseif mode == "on" then
        side.queryDesc:SetText("on: this addon always asks the server")
    else
        side.queryDesc:SetText("off: only listens to other addons")
    end
end

local originalCreateOptionsPanel = ChronicleLog.CreateOptionsPanel
function ChronicleLog:CreateOptionsPanel()
    originalCreateOptionsPanel(self)
    if self.optionsPanel then Ursol:CreateOptions(self.optionsPanel) end
end

local originalRefreshOptionsPanel = ChronicleLog.RefreshOptionsPanel
function ChronicleLog:RefreshOptionsPanel()
    originalRefreshOptionsPanel(self)
    Ursol:RefreshOptions()
end
