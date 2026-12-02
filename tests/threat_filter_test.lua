local f = dofile("tests/threat_test_support.lua")
local u = ChronicleUrsol
local function list(count, value)
    local entries = {}
    for i = 1, count do entries[i] = "P" .. i .. ":0:" .. (value or 100) .. ":25.24:1" end
    return table.concat(entries, ";") .. ";"
end
local function check(time, guid, name, source, text, expected)
    f.now = time
    local before = table.getn(f.writes)
    u:WriteThreat(guid, name, source, text)
    assert(table.getn(f.writes) - before == expected, "unexpected write at " .. time)
end
-- Independent expected decisions, including exact expiry and dedup boundaries.
check(100, "mob", "Boss", "self", list(10), 1)
check(100.25, "mob", "Boss", "self", list(4), 0)
check(100.5, "mob", "Boss", "relay:A", list(4), 1)
check(100.75, "mob", "Boss", "self", list(5), 0)
check(101, "mob", "Boss", "self", list(10), 1)
check(102, "mob", "Boss", "self", list(4), 0)
check(102.5, "mob", "Boss", "self", list(4), 1)
check(102.75, "mob", "Boss", "self", list(4), 0)
check(103, "other", "Boss", "self", list(1), 1)
check(103.25, "", "Boss A", "self", list(10), 1)
check(103.5, "", "Boss B", "self", list(1), 1)
check(103.75, "", "Boss A", "self", list(4), 0)
check(104, "mob", "Boss", "self", list(4), 1)
check(104.25, "mob", "Boss", "self", list(4, 101), 1)
check(104.5, "mob", "Boss", "self", "", 0)
check(104.5, "mob", "Boss", "self", nil, 0)
assert(u.CountThreatEntries(";a;;b;") == 2)
assert(u.CountThreatEntries("") == 0)
assert(f.writes[1][5] == string.gsub(list(10), "25%.24", "25.2"), "rounding retained")
u:Cleanup(135)
assert(next(u.fullThreat) == nil, "full table history must expire")
u.fullThreat.x = { count = 10, time = 135 }
u:Reset()
assert(next(u.fullThreat) == nil, "reset must clear filter history")
check(135, "mob", "Boss", "self", list(1), 1)
print("threat_filter_test.lua: ok")
