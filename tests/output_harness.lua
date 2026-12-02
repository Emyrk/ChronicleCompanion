-- Output-equivalence harness for ChronicleCompanion (Lua 5.0.3)
-- usage: lua50 output_harness.lua <addonRoot> <outFile> [seed] [seconds] [mode] [bench]
--   mode "full" (default): Ursol on, ClassicAPI-style UnitPosition
--   mode "nopos": UnitPosition missing; mode "superwow": 3-value UnitPosition
--   mode "mismatch": GetUnitField("aura") differs from GetUnitData().aura
--   bench "old"/"new": print CPU time and KB allocated; "null": same run
--   without calling the addon (baseline to subtract)
-- Feeds a fixed pseudo-random raid (40 players, up to 120 mobs) through the
-- addon and writes every byte the addon writes to its files to <outFile>.
-- Run it on two checkouts (before / after a change) with the same arguments
-- and compare the two output files: they must be identical.

function setglobal(n, v) _G[n] = v end
function getglobal(n) return _G[n] end
local ROOT = arg[1]
local OUT = arg[2]
local SEED = tonumber(arg[3] or "12345")
local SECONDS = tonumber(arg[4] or "300")
local MODE = arg[5] or "full"

-- ---------------------------------------------------------------------------
-- deterministic RNG (independent of math.random)
-- ---------------------------------------------------------------------------
local rs = SEED
local function rnd()
    rs = math.mod(rs * 1103515245 + 12345, 2147483648)
    return rs / 2147483648
end
local function ri(a, b) return a + math.floor(rnd() * (b - a + 1)) end
local function pick(t) return t[ri(1, table.getn(t))] end

-- ---------------------------------------------------------------------------
-- WoW globals
-- ---------------------------------------------------------------------------
strsub, strfind, strlen, strlower, strupper = string.sub, string.find, string.len, string.lower, string.upper
gsub, format, strrep = string.gsub, string.format, string.rep
tinsert, tremove, getn = table.insert, table.remove, table.getn
mod = math.mod
floor = math.floor

local simTime = 1000.0
local frameNo = 0
function GetTime() return simTime end
function time() return 1763500000 + math.floor(simTime) end
local realDate = os.date
function date(fmt, t) return realDate(fmt, t or time()) end

local FILES = {}
local FILE_ORDER = {}
function WriteCustomFile(name, content, mode)
    if not FILES[name] then FILES[name] = {}; table.insert(FILE_ORDER, name) end
    if mode == "w" then FILES[name] = {} end
    table.insert(FILES[name], content)
    return true
end
function ReadCustomFile(name) return nil end
function CustomFileExists(name) return FILES[name] ~= nil end

DEFAULT_CHAT_FRAME = { AddMessage = function() end }
ChatFrame1 = DEFAULT_CHAT_FRAME
UISpecialFrames = {}
StaticPopupDialogs = {}
function StaticPopup_Show() end
function SetCVar() end
function GetCVar(n) return "200" end
function GetBuildInfo() return "1.18.1", "7272", "Mar 20 2026" end
function GetAddOnMetadata() return "1.1" end
function GetRealmName() return "N'Zoth" end
function GetRealZoneText() return "Molten Core" end
function GetNumSavedInstances() return 1 end
function GetSavedInstanceInfo(i) return "Molten Core", 4242 end
function IsInInstance() return 1, "raid" end
function UnitIsGhost() return nil end
function GetLocale() return "enUS" end
function GetNumSpellTabs() return 0 end
function GetSpellTabInfo() return nil, nil, 0, 0 end
-- Include outgoing requests and their simulated timestamps, not just log files:
-- a quiet threat query scheduled on a different frame is still a regression.
function SendAddonMessage(prefix, message, channel, target)
    WriteCustomFile("HARNESS_ADDON_MESSAGES", string.format("%.9f %s %s %s %s\n",
        simTime, prefix, message, channel or "", target or ""), "a")
end
function UnitIsConnected() return 1 end
function GetInventoryItemLink() return nil end
function GetEquippedItem() return nil end
function GetGuildInfo() return nil end
function UnitClass(u) return "Warrior", "WARRIOR" end
function UnitRace(u) return "Human", "Human" end
function UnitSex(u) return 2 end
function GetTalentInfo() return nil end
function GetNumTalentTabs() return 0 end
function GetTalentTabInfo() return nil end
function GetNumTalents() return 0 end
function UnitCanAttack() return 1 end
SUPERWOW_VERSION = "2.2"
NAMPOWER_VERSION = "4.6.1"
CLASSIC_API_VERSION = 12101
function GetNampowerVersion() return 4, 6, 1 end

-- frames
local FRAMES = {}
local frameMT = { __index = function(t, k) return function() end end }
function CreateFrame(kind, name, parent)
    local f = { scripts = {}, events = {}, name = name }
    f.SetScript = function(self, s, fn) self.scripts[s] = fn end
    f.GetScript = function(self, s) return self.scripts[s] end
    f.RegisterEvent = function(self, e) self.events[e] = true end
    f.UnregisterEvent = function(self, e) self.events[e] = nil end
    f.IsShown = function() return nil end
    setmetatable(f, frameMT)
    table.insert(FRAMES, f)
    if name then setglobal(name, f) end
    return f
end

-- ---------------------------------------------------------------------------
-- World
-- ---------------------------------------------------------------------------
local units = {}      -- guid -> data
local tokens = {}     -- token -> guid
local players, mobs = {}, {}
local playerTarget = {} -- token -> guid

local function newAura()
    local a, s = {}, {}
    for i = 1, 48 do
        if rnd() < 0.15 then a[i] = ri(1, 30000) else a[i] = 0 end
        s[i] = ri(0, 3)
    end
    return a, s
end

local function mkUnit(guid, isPlayer, i)
    local u = {
        guid = guid, player = isPlayer, name = (isPlayer and "Player" or "Mob") .. i,
        health = ri(1000, 9000), maxHealth = 9000, bytes0 = ri(0, 3) * 16777216 + 1234,
        power = { ri(0, 5000), ri(0, 1000), ri(0, 100), ri(0, 100), ri(0, 100) },
        maxPower = { 5000, 1000, 100, 100, 100 },
        flags = (rnd() < 0.5) and 524288 or 0, target = "0x0000000000000000",
        x = rnd() * 1000, y = rnd() * 1000, z = rnd() * 100, level = 60, gone = false,
    }
    u.aura, u.auraApplications = newAura()
    units[guid] = u
    return u
end

for i = 1, 40 do
    local guid = string.format("0x00000000000%05d", i)
    table.insert(players, guid)
    mkUnit(guid, true, i)
    tokens["raid" .. i] = guid
end
tokens["player"] = players[1]
local nextMob = 1
local function spawnMob()
    local guid = string.format("0xF1300000%08d", nextMob)
    nextMob = nextMob + 1
    local u = mkUnit(guid, false, nextMob)
    table.insert(mobs, guid)
    return guid
end
for i = 1, 30 do spawnMob() end

local function resolve(unit)
    if type(unit) ~= "string" then return nil end
    if units[unit] then return units[unit] end
    local g = tokens[unit]
    if g then return units[g] end
    local _, _, base = strfind(unit, "^(.-)target$")
    if base then
        local bg = base == "player" and tokens.player or tokens[base]
        local bu = bg and units[bg]
        if bu and units[bu.target] then return units[bu.target] end
        return nil
    end
    local _, _, m = strfind(unit, "^mark(%d)$")
    if m then
        local g2 = MARKS_BY_INDEX and MARKS_BY_INDEX[tonumber(m)]
        return g2 and units[g2]
    end
    return nil
end

local FIELD_POWER = { power1 = 1, power2 = 2, power3 = 3, power4 = 4, power5 = 5 }
local FIELD_MAXPOWER = { maxPower1 = 1, maxPower2 = 2, maxPower3 = 3, maxPower4 = 4, maxPower5 = 5 }
local function copy(t) local c = {}; for i = 1, 48 do c[i] = t[i] end; return c end
function GetUnitField(unit, field)
    local u = resolve(unit)
    if not u then return nil end
    if u.gone then error("unit not found") end
    if field == "health" then return u.health end
    if field == "maxHealth" then return u.maxHealth end
    if field == "bytes0" then return u.bytes0 end
    if field == "flags" then return u.flags end
    if field == "target" then return u.target end
    if field == "charm" then return "0x0000000000000000" end
    if field == "aura" then
        local c = copy(u.aura)
        if MODE == "mismatch" then c[1], c[48] = c[48], c[1] + 1 end
        return c
    end
    if field == "auraApplications" then return copy(u.auraApplications) end
    if FIELD_POWER[field] then return u.power[FIELD_POWER[field]] end
    if FIELD_MAXPOWER[field] then return u.maxPower[FIELD_MAXPOWER[field]] end
    error("bad field " .. tostring(field))
end
function GetUnitData(unit)
    local u = resolve(unit)
    if not u or u.gone then return nil end
    return { aura = copy(u.aura), auraApplications = copy(u.auraApplications), health = u.health }
end
function GetUnitGUID(unit)
    if type(unit) == "string" and strfind(unit, "owner$") then return nil end
    local u = resolve(unit)
    return u and u.guid or nil
end
function UnitExists(unit)
    local u = resolve(unit)
    if u then return 1, u.guid end
    return nil
end
function UnitName(unit)
    local u = resolve(unit)
    return u and u.name or nil
end
function UnitIsUnit(a, b)
    local ua, ub = resolve(a), resolve(b)
    return (ua and ub and ua == ub) and 1 or nil
end
function UnitIsPlayer(unit)
    local u = resolve(unit)
    return (u and u.player) and 1 or nil
end
function UnitCanCooperate(a, b) local u = resolve(b); return (u and u.player) and 1 or nil end
function UnitLevel(unit) local u = resolve(unit); return u and u.level or 0 end
function UnitHealthMax(unit) local u = resolve(unit); return u and u.maxHealth or 0 end
function UnitPowerType(unit) local u = resolve(unit); return u and math.floor(u.bytes0 / 16777216) or 0 end
local playerInCombat = false
function UnitAffectingCombat(unit) return playerInCombat and 1 or nil end
function GetNumRaidMembers() return 40 end
function GetNumPartyMembers() return 0 end
function GetRaidRosterInfo(i) return "Player" .. i, 0, math.mod(i - 1, 8) + 1 end
MARKS_BY_INDEX = {}
function GetRaidTargetIndex(unit)
    local u = resolve(unit)
    if not u then return nil end
    for i = 1, 8 do if MARKS_BY_INDEX[i] == u.guid then return i end end
    return nil
end
if MODE ~= "nopos" then
    if MODE == "superwow" then
        function UnitPosition(unit)
            local u = resolve(unit)
            if not u or u.gone then return nil end
            return u.x, u.y, u.z
        end
    else
        function UnitPosition(unit)
            local u = resolve(unit)
            if not u then return nil end
            if u.gone then error("gone") end
            return u.y, u.x, u.z, 409
        end
        function GetInstanceInfo() return "Molten Core", "raid", 1, "", 40, 0, false, 409 end
    end
end

-- ---------------------------------------------------------------------------
-- Load the addon (toc order, without UI-only files)
-- ---------------------------------------------------------------------------
ChronicleCompanionDB = { advancedLog = { enabled = true, autoCombatSave = true, _migrated_autoCombatSave = true } }
ChronicleCompanionCharDB = {}
local files = {
    "util.lua", "file.lua",
    "advancedlogging/core.lua", "advancedlogging/units.lua", "advancedlogging/combatant.lua",
    "advancedlogging/talents.lua", "advancedlogging/config.lua", "advancedlogging/ursol.lua",
    "core.lua",
}
for _, f in ipairs(files) do
    local chunk, err = loadfile(ROOT .. "/" .. f)
    if not chunk then error(err) end
    chunk()
end
ChronicleMinimapButton = nil

ChronicleLog:Init()

local function fire(ev, a1, a2, a3, a4, a5, a6, a7, a8, a9)
    event = ev
    arg1, arg2, arg3, arg4, arg5, arg6, arg7, arg8, arg9 = a1, a2, a3, a4, a5, a6, a7, a8, a9
    for _, f in ipairs(FRAMES) do
        if f.events[ev] and f.scripts.OnEvent then
            this = f
            f.scripts.OnEvent()
        end
    end
end
local function update()
    for _, f in ipairs(FRAMES) do
        if f.scripts.OnUpdate then
            this = f
            arg1 = 0.016
            f.scripts.OnUpdate()
        end
    end
end

fire("PLAYER_ENTERING_WORLD")

-- ---------------------------------------------------------------------------
-- Simulation
-- ---------------------------------------------------------------------------
local function anyUnit()
    if rnd() < 0.5 then return pick(players) end
    return pick(mobs)
end
local function unitEventArgs(guid)
    local u = units[guid]
    local raidIndex = 0
    if u.player then
        for i = 1, 40 do if players[i] == guid then raidIndex = i end end
    end
    -- isPlayer, isTarget, isMouseover, isPet, partyIndex, raidIndex (strings sometimes)
    local isPlayer = (guid == players[1]) and 1 or 0
    if rnd() < 0.3 then return guid, isPlayer, 0, 0, 0, "0", tostring(raidIndex) end
    return guid, isPlayer, 0, 0, 0, 0, raidIndex
end

local settingsToggles = {
    function() ChronicleUrsol:Set("position", rnd() < 0.7) end,
    function() ChronicleUrsol:Set("unitState", rnd() < 0.8) end,
    function() ChronicleUrsol:Set("target", rnd() < 0.8) end,
    function() ChronicleUrsol:Set("combat", rnd() < 0.8) end,
    function() ChronicleUrsol:Set("marks", rnd() < 0.8) end,
    function() ChronicleUrsol:Set("threat", rnd() < 0.8) end,
    function() ChronicleUrsol:Set("positionMinMove", pick({ 0.5, 1, 2, "x" })) end,
    function() ChronicleUrsol:Set("targetInterval", pick({ 0.25, 0.1, 0.5 })) end,
    function() ChronicleUrsol:Set("positionInterval", pick({ 1, 0.5, 2 })) end,
    function() ChronicleUrsol:Set("threatInterval", pick({ 1, 0.1, 2 })) end,
    function() ChronicleUrsol:Set("threatQuery", pick({ "on", "auto", "off" })) end,
    function() ChronicleUrsol:Set("threatLimit", pick({ 10, 40, "5", "invalid" })) end,
    function() ChronicleUrsol:Slash("unitstate", "on") end,
    function() -- "Reset Settings" button
        ChronicleCompanionDB.advancedLog = {}
        ChronicleLog:InitConfig()
    end,
    function() -- SavedVariables root replacement
        ChronicleCompanionDB = { advancedLog = {} }
        ChronicleLog:InitConfig()
    end,
}

local BENCH = arg[6]
if BENCH then collectgarbage(4000000) end
if BENCH == "null" then fire = function() end; update = function() end end
local kb0 = gcinfo()
local t0 = os.clock()
local endTime = simTime + SECONDS
while simTime < endTime do
    frameNo = frameNo + 1
    simTime = simTime + 0.010 + rnd() * 0.02

    -- world evolution
    if rnd() < 0.02 then playerInCombat = not playerInCombat end
    if rnd() < 0.03 and table.getn(mobs) < 120 then
        for k = 1, ri(1, 25) do spawnMob() end
    end
    for k = 1, ri(0, 12) do
        local u = units[anyUnit()]
        local r = rnd()
        if r < 0.3 then u.health = math.max(0, u.health - ri(0, 800))
        elseif r < 0.45 then u.power[ri(1, 5)] = ri(0, 5000)
        elseif r < 0.6 then u.x = u.x + (rnd() - 0.5) * pick({ 0.1, 0.6, 3 }); u.y = u.y + (rnd() - 0.5) * 0.4
        elseif r < 0.7 then u.target = (rnd() < 0.2) and "0x0000000000000000" or pick(players)
        elseif r < 0.78 then u.flags = (u.flags == 0) and 524288 or (rnd() < 0.5 and 0 or -2147483648 + 524288)
        elseif r < 0.8 then u.bytes0 = ri(0, 4) * 16777216 + 77
        elseif r < 0.82 then u.maxHealth = ri(5000, 10000)
        elseif r < 0.84 then u.aura, u.auraApplications = newAura()
        elseif r < 0.85 and not u.player then u.gone = not u.gone
        end
    end
    for i = 1, 40 do
        if rnd() < 0.01 then units[players[i]].target = pick(mobs) end
    end

    -- events
    local n = ri(0, 25)
    for k = 1, n do
        local r = rnd()
        local a, b = anyUnit(), anyUnit()
        if r < 0.15 then
            fire("SPELL_DAMAGE_EVENT_OTHER", a, b, ri(1, 30000), ri(0, 5000), "0,0,0", pick({ 0, 2 }), ri(0, 6), "2,0,0,0")
        elseif r < 0.2 then
            fire("SPELL_DAMAGE_EVENT_SELF", a, players[1], ri(1, 30000), ri(0, 5000), "0,0,0", 0, 1, "2,0,0,0")
        elseif r < 0.27 then
            fire("AUTO_ATTACK_OTHER", a, b, ri(0, 900), 2, 1, 1, 0, 0, 0)
        elseif r < 0.34 then
            fire("SPELL_GO_OTHER", 0, ri(1, 30000), a, b, 0, 1, 0)
        elseif r < 0.38 then
            fire("SPELL_START_OTHER", 0, ri(1, 30000), a, b, 0, 1500, 0, 0)
        elseif r < 0.42 then
            fire(pick({ "BUFF_ADDED_OTHER", "BUFF_REMOVED_OTHER", "DEBUFF_ADDED_OTHER", "DEBUFF_REMOVED_OTHER" }), a, ri(1, 32), ri(1, 30000), 1, 60, ri(0, 47), 0)
        elseif r < 0.62 then
            fire("UNIT_HEALTH_GUID", unitEventArgs(a))
        elseif r < 0.78 then
            fire(pick({ "UNIT_MANA_GUID", "UNIT_RAGE_GUID", "UNIT_ENERGY_GUID" }), unitEventArgs(a))
        elseif r < 0.82 then
            fire("UNIT_FLAGS_GUID", unitEventArgs(a))
        elseif r < 0.84 then
            fire("SPELL_HEAL_BY_OTHER", a, b, ri(1, 30000), ri(0, 3000), 0, 0)
        elseif r < 0.85 then
            fire("UNIT_DIED", a)
        elseif r < 0.86 then
            fire("SPELL_FAILED_SELF", ri(1, 30000), 2, pick({ 0, 1 }))
        elseif r < 0.87 then
            fire("SPELL_MISS_OTHER", a, b, ri(1, 30000), ri(0, 11))
        elseif r < 0.9 then
            local msgs = {
                { "TWT", "TWTRelayV2:Mob5#Player3:1:1500:100.000000:1;Player4:0:900:60.123456:0;", "RAID", "Player3" },
                { "TWT", "PFTPTankV1:Mob7:" .. pick(mobs) .. ":Player2:99.950000;", "RAID", "Player2" },
                { "TWT", "TWTRelayV2:bad", "RAID", "Player9" },
                { "TWT_UDTSv4", "TWTv4=Player1:1:100:100.000000:1;Player5:0:50:50.049999:0#TMTv1=Mob1:" .. pick(mobs) .. ":Player1:100.000000", "RAID", "Player1" },
                { "TW_CHAT_MSG_WHISPER", "\tINSTransmogs;start", "WHISPER", "Player" .. ri(2, 40) },
                { "TW_CHAT_MSG_WHISPER", "\tINSTransmogs;" .. ri(1, 19) .. ";" .. ri(1, 9999) .. ";" .. ri(1, 9999), "WHISPER", "Player" .. ri(2, 6) },
                { "TW_CHAT_MSG_WHISPER", "INSTransmogs;end", "WHISPER", "Player" .. ri(2, 6) },
                { "BigWigs", "something", "RAID", "Player8" },
                { "TWT", "XTWTRelayV2:no", "RAID", "Player8" },
            }
            local m = pick(msgs)
            fire("CHAT_MSG_ADDON", m[1], m[2], m[3], m[4])
        elseif r < 0.905 then
            MARKS_BY_INDEX[ri(1, 8)] = (rnd() < 0.3) and nil or pick(mobs)
            fire("RAID_TARGET_UPDATE")
        elseif r < 0.91 then
            fire("PLAYER_REGEN_ENABLED")
        elseif r < 0.912 then
            pick(settingsToggles)()
            -- Options/event code may read settings again before OnUpdate.
            ChronicleUrsol:Active("position")
        elseif r < 0.9125 then
            fire("ZONE_CHANGED_NEW_AREA")
        elseif r < 0.913 then
            fire("RAID_ROSTER_UPDATE")
        end
    end
    update()
end
local elapsed = os.clock() - t0
local allocKB = gcinfo() - kb0
if BENCH then io.stderr:write(string.format("BENCH cpu=%.3f allocKB=%d\n", elapsed, allocKB)) end

ChronicleLog:FlushToFile()

local out = io.open(OUT, "wb")
for _, name in ipairs(FILE_ORDER) do
    out:write("=== FILE " .. name .. "\n")
    for _, piece in ipairs(FILES[name]) do out:write(piece) end
end
out:close()
io.stderr:write(string.format("frames=%d cpu=%.3fs mem=%dKB\n", frameNo, elapsed, gcinfo()))

-- direct RoundThreatList cases
local cases = {
    "", ";", ";;", "a", "a:b", "a:b:c", "a:b:c:", "a:b:c:12.345", "a:b:c:12.35:0;",
    "Koniz:1:157:100.000000:0;", "Koniz:1:157:100.000000:0;Bob:0:1:33.333333:1",
    "x:y:z:abc:1;x:y:z::1;;q", "m:0xF130000000000001:p:99.95;m2:g:p2:0.04;",
    "a::::;::::", "1:2:3:4:5:6:7:8;9", "n:0:0:-12.25:0;", "n:0:0:1e3:0",
}
local out2 = io.open(OUT, "ab")
for _, c in ipairs(cases) do
    out2:write("ROUND[" .. c .. "]=[" .. ChronicleUrsol.RoundThreatList(c) .. "]\n")
end
out2:close()
