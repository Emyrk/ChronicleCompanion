// ThreatRebuild - rebuilds per-player threat on Firemaw from ChronicleCompanion logs
// and checks it against the server's THREAT lines (top 9 + requester).
//
//   dotnet run ThreatRebuild.cs -- --sql <dir> [--out <dir>] [--boss Firemaw] <log> [<log> ...]
//
// See README.md for the model, its coefficients and its limits.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;

var inv = CultureInfo.InvariantCulture;
string sqlDir = "";
string outDir = Path.Combine(Directory.GetCurrentDirectory(), "out");
string bossName = "Firemaw";
var logs = new List<string>();
const string usage = "usage: dotnet run ThreatRebuild.cs -- --sql <dir> [--out <dir>] [--boss Firemaw] <log> [...]";
for (int i = 0; i < args.Length; i++)
{
    string arg = args[i];
    if (arg == "--help" || arg == "-h") { Console.WriteLine(usage); return; }
    if (arg == "--sql" || arg == "--out" || arg == "--boss")
    {
        if (i + 1 == args.Length || args[i + 1].StartsWith("--"))
        {
            Console.Error.WriteLine("Missing value for " + arg + "\n" + usage);
            Environment.ExitCode = 1;
            return;
        }
        string value = args[++i];
        if (arg == "--sql") sqlDir = value;
        else if (arg == "--out") outDir = value;
        else bossName = value;
    }
    else if (arg.StartsWith("--"))
    {
        Console.Error.WriteLine("Unknown option: " + arg + "\n" + usage);
        Environment.ExitCode = 1;
        return;
    }
    else logs.Add(arg);
}
if (logs.Count == 0 || string.IsNullOrWhiteSpace(sqlDir))
{
    Console.Error.WriteLine("Provide --sql and at least one log.\n" + usage);
    Environment.ExitCode = 1;
    return;
}
foreach (var path in logs.Concat(new[] {
    Path.Combine(sqlDir, "tw_world_spell_threat.sql"),
    Path.Combine(sqlDir, "tw_world_spell_template.sql") }))
{
    if (!File.Exists(path))
    {
        Console.Error.WriteLine("Input file not found: " + path);
        Environment.ExitCode = 1;
        return;
    }
}

var spells = SpellData.Load(sqlDir);
Console.WriteLine($"spell_template: {spells.Template.Count} spells, spell_threat: {spells.Threat.Count}");

var report = new StringBuilder();
var jetCsv = new StringBuilder("log,fight,time_s,jet,victim,class,est_rank,players,percentile,est_threat,top_threat,victim_anchored_age_s,first_of_jet,dist_rank_to_jet,players_with_pos,dist_to_jet_yd\n");
var accCsv = new StringBuilder("log,fight,time_s,player,class,server,pure_model,anchored_pred,prev_anchor_age_s\n");
var allFights = new List<Fight>();
var seenFights = new HashSet<long>();

foreach (var log in logs)
{
    Console.WriteLine("reading " + log);
    var replay = new Replay(spells, bossName, Path.GetFileName(log));
    foreach (var line in File.ReadLines(log)) replay.Line(line);
    replay.EndAll();
    foreach (var f in replay.Fights)
    {
        // the same kill logged by two characters of the same raid: keep the first
        long key = f.Start / 20000;
        if (seenFights.Contains(key) || seenFights.Contains(key - 1) || seenFights.Contains(key + 1))
        {
            f.Duplicate = true;
        }
        else seenFights.Add(key);
        allFights.Add(f);
    }
}

Report.Write(report, jetCsv, accCsv, allFights, spells);
Directory.CreateDirectory(outDir);
File.WriteAllText(Path.Combine(outDir, "report.txt"), report.ToString());
File.WriteAllText(Path.Combine(outDir, "jets.csv"), jetCsv.ToString());
File.WriteAllText(Path.Combine(outDir, "accuracy.csv"), accCsv.ToString());
Console.WriteLine(report.ToString());
Console.WriteLine("written to " + outDir);

// =============================================================================
// Server spell data (OctoSim copies of the tortoise-wow world tables)
// =============================================================================
class SpellInfo
{
    public int Id, School;
    public string Name = "";
    public int[] Effect = new int[3], Aura = new int[3], Base = new int[3], Misc = new int[3];
}

class SpellData
{
    public Dictionary<int, SpellInfo> Template = new();
    public Dictionary<int, (int flat, double mult)> Threat = new();

    public const int AURA_MOD_THREAT = 10;        // % threat, misc = school mask
    public const int AURA_MOD_TOTAL_THREAT = 136; // flat, temporary (Fade)
    public const int EFFECT_THREAT = 63;          // flat threat (Feint is negative)
    public const int EFFECT_ATTACK_ME = 114;      // Taunt: threat = top of the table

    public static SpellData Load(string dir)
    {
        var d = new SpellData();
        foreach (var row in Sql.Rows(Path.Combine(dir, "tw_world_spell_threat.sql"), "spell_threat"))
        {
            // (entry, Threat, multiplier, ap_bonus)
            d.Threat[int.Parse(row[0])] = (int.Parse(row[1]), double.Parse(row[2], CultureInfo.InvariantCulture));
        }
        foreach (var row in Sql.RowsNamed(Path.Combine(dir, "tw_world_spell_template.sql"), "spell_template"))
        {
            var s = new SpellInfo { Id = int.Parse(row["entry"]), School = int.Parse(row["school"]), Name = row["name"] };
            for (int k = 0; k < 3; k++)
            {
                s.Effect[k] = int.Parse(row["effect" + (k + 1)]);
                s.Aura[k] = int.Parse(row["effectApplyAuraName" + (k + 1)]);
                s.Base[k] = int.Parse(row["effectBasePoints" + (k + 1)]);
                s.Misc[k] = int.Parse(row["effectMiscValue" + (k + 1)]);
            }
            d.Template[s.Id] = s;
        }
        return d;
    }

    public SpellInfo Get(int id) => Template.TryGetValue(id, out var s) ? s : null;

    /// threat % of a buff for a school mask (1 + sum), and flat temporary threat
    public double ThreatPct(int spellId, int schoolMask)
    {
        var s = Get(spellId);
        if (s == null) return 1;
        double m = 1;
        for (int k = 0; k < 3; k++)
            if (s.Aura[k] == AURA_MOD_THREAT && (s.Misc[k] & schoolMask) != 0)
                m *= 1 + (s.Base[k] + 1) / 100.0;
        return m;
    }
    public double TotalThreat(int spellId)
    {
        var s = Get(spellId);
        if (s == null) return 0;
        double t = 0;
        for (int k = 0; k < 3; k++) if (s.Aura[k] == AURA_MOD_TOTAL_THREAT) t += s.Base[k] + 1;
        return t;
    }
    public bool HasThreatAura(int spellId)
    {
        var s = Get(spellId);
        if (s == null) return false;
        for (int k = 0; k < 3; k++) if (s.Aura[k] == AURA_MOD_THREAT || s.Aura[k] == AURA_MOD_TOTAL_THREAT) return true;
        return false;
    }
}

static class Sql
{
    /// rows of `INSERT INTO table VALUES (...),(...)`, as raw strings
    public static IEnumerable<List<string>> Rows(string path, string table)
    {
        foreach (var line in File.ReadLines(path))
        {
            if (!line.StartsWith("INSERT INTO `" + table + "`")) continue;
            int p = line.IndexOf(" VALUES ", StringComparison.Ordinal) + 8;
            foreach (var t in Tuples(line, p)) yield return t;
        }
    }

    public static IEnumerable<Dictionary<string, string>> RowsNamed(string path, string table)
    {
        // header "INSERT INTO `t` (`a`, `b`, ...) VALUES" then one "(...)," row per line
        string[] cols = null;
        foreach (var line in File.ReadLines(path))
        {
            if (line.StartsWith("INSERT INTO `" + table + "`"))
            {
                int a = line.IndexOf('(');
                int b = line.LastIndexOf(") VALUES", StringComparison.Ordinal);
                cols = line.Substring(a + 1, b - a - 1).Split(',').Select(c => c.Trim().Trim('`')).ToArray();
                if (line.Length > b + 9) foreach (var t in Tuples(line, b + 9)) yield return Named(cols, t);
                continue;
            }
            if (cols == null || !line.StartsWith("(")) { if (cols != null && !line.StartsWith("(")) cols = null; continue; }
            foreach (var t in Tuples(line, 0)) yield return Named(cols, t);
        }
    }

    static Dictionary<string, string> Named(string[] cols, List<string> t)
    {
        var d = new Dictionary<string, string>(cols.Length);
        for (int i = 0; i < cols.Length && i < t.Count; i++) d[cols[i]] = t[i].Trim();
        return d;
    }

    static IEnumerable<List<string>> Tuples(string s, int p)
    {
        var sb = new StringBuilder();
        while (p < s.Length)
        {
            if (s[p] != '(') { p++; continue; }
            p++;
            var vals = new List<string>();
            sb.Clear();
            bool inStr = false;
            for (; p < s.Length; p++)
            {
                char c = s[p];
                if (inStr)
                {
                    if (c == '\\' && p + 1 < s.Length) { sb.Append(s[++p]); continue; }
                    if (c == '\'') { inStr = false; continue; }
                    sb.Append(c);
                    continue;
                }
                if (c == '\'') { inStr = true; continue; }
                if (c == ',') { vals.Add(sb.ToString()); sb.Clear(); continue; }
                if (c == ')') { vals.Add(sb.ToString()); sb.Clear(); p++; break; }
                sb.Append(c);
            }
            yield return vals;
        }
    }
}

// =============================================================================
// Replay of one log
// =============================================================================
class Entity
{
    public string Guid = "", Name = "", Class = "";
    public bool IsPlayer;
    public string Owner = "";
    public Dictionary<int, int> Auras = new();   // spellId -> count
    public int Hp = -1, MaxHp = -1;
    public double X, Y; public bool HasPos;
}

class Sample
{
    public double Time;          // seconds from fight start
    public string Name = "";
    public double Server, Pure, Anchored, Age;
    public double Gain = double.NaN, PredGain = double.NaN;  // since the previous anchor
}

class JetHit
{
    public double Time;
    public string Jet = "", Victim = "", Class = "";
    public int Rank, Players;
    public double Est, Top, AnchorAge;
    public bool First;            // first 46855 of this jet
    public int DistRank, NPos;    // victim's rank by distance to the jet (1 = nearest), players with a position
    public double Dist = double.NaN;
    public int BossDistRank, BossNPos;  // victim's rank by distance to the boss (1 = nearest)
    public bool LowestOfClass;          // lowest estimated threat among living players of its class
    public int ClassCount;
    // every living candidate at that moment: threat percentile (0 top), boss distance percentile (0 nearest), yards
    public List<(string name, double tp, double dp, double yd)> Cands = new();
    public double VictimTp = double.NaN, VictimDp = double.NaN, VictimYd = double.NaN;
    public List<(string name, double threat, bool anchored)> Table = new();
}

class Fight
{
    public string Log = "";
    public string BossGuid = "";
    public long Start, End;
    public bool Killed, Duplicate;
    public List<Sample> Samples = new();
    public List<JetHit> Jets = new();
    public int Anchors, Buffets;
    public double Scale = double.NaN;
    public Dictionary<string, double> FinalPure = new();
    public List<string> Drops = new();
}

class Replay
{
    readonly SpellData sp;
    readonly string boss, logName;
    public readonly List<Fight> Fights = new();
    readonly Dictionary<string, Entity> ents = new();
    readonly Dictionary<string, string> byName = new();
    readonly HashSet<string> bossGuids = new();

    // current fight state
    Fight cur;
    readonly Dictionary<string, double> pure = new();       // model threat (no anchoring), model units
    readonly Dictionary<string, double> sinceAnchor = new(); // model threat since the player's last anchor
    readonly Dictionary<string, double> anchorVal = new();   // last server value (server units)
    readonly Dictionary<string, double> anchorTime = new();
    readonly Dictionary<string, double> calibNum = new(), calibDen = new();
    readonly HashSet<string> dead = new();
    readonly Dictionary<string, double> tempThreat = new();  // Fade-like auras: guid|spell -> amount
    double scale = double.NaN;  // server units per model unit, learnt online
    double scaleNum, scaleDen;
    long lastBossEvent;

    public Replay(SpellData s, string bossName, string log) { sp = s; boss = bossName; logName = log; }

    Entity E(string guid)
    {
        if (!ents.TryGetValue(guid, out var e))
        {
            e = new Entity { Guid = guid, IsPlayer = guid.StartsWith("0x00000000") };
            ents[guid] = e;
        }
        return e;
    }

    static bool IsUnitGuid(string g) => g.Length > 2 && g != "0x0000000000000000";

    double T(long ts) => (ts - cur.Start) / 1000.0;

    public void Line(string line)
    {
        var f = line.Split('|');
        if (f.Length < 2 || f[0] == "0") return;
        if (!long.TryParse(f[0], out long ts)) return;
        string ev = f[1];
        switch (ev)
        {
            case "UNIT_INFO":
                {
                    if (f.Length < 9) return;
                    var e = E(f[2]);
                    e.Name = f[4];
                    e.Owner = f[6];
                    if (e.IsPlayer || IsUnitGuid(e.Owner)) byName[e.Name] = e.Guid;
                    if (e.Name == boss) bossGuids.Add(e.Guid);
                    // full aura list: resync
                    e.Auras.Clear();
                    foreach (var a in f[7].Split(',', StringSplitOptions.RemoveEmptyEntries))
                    {
                        var kv = a.Split('=');
                        if (int.TryParse(kv[0], out int id)) e.Auras[id] = 1;
                    }
                    break;
                }
            case "COMBATANT_INFO":
                if (f.Length > 4) { var e = E(f[2]); e.Name = f[3]; e.Class = f[4]; e.IsPlayer = true; byName[e.Name] = e.Guid; }
                break;
            case "BUFF_ADD":
            case "DEBUFF_ADD":
                if (f.Length > 4 && int.TryParse(f[4], out int add))
                {
                    var e = E(f[2]);
                    e.Auras[add] = e.Auras.TryGetValue(add, out int c) ? c + 1 : 1;
                    if (cur != null && InFight(e.Guid))
                    {
                        double tt = sp.TotalThreat(add);
                        if (tt != 0) { AddThreat(e.Guid, tt * 1.0, ts, raw: true); tempThreat[e.Guid + "|" + add] = tt; }
                    }
                }
                break;
            case "BUFF_REM":
            case "DEBUFF_REM":
                if (f.Length > 4 && int.TryParse(f[4], out int rem))
                {
                    var e = E(f[2]);
                    if (e.Auras.TryGetValue(rem, out int c)) { if (c <= 1) e.Auras.Remove(rem); else e.Auras[rem] = c - 1; }
                    if (cur != null && tempThreat.TryGetValue(e.Guid + "|" + rem, out double tt))
                    {
                        AddThreat(e.Guid, -tt, ts, raw: true);
                        tempThreat.Remove(e.Guid + "|" + rem);
                    }
                }
                break;
            case "UNIT_STATE":
                if (f.Length > 4)
                {
                    var e = E(f[2]);
                    if (int.TryParse(f[3], out int hp)) e.Hp = hp;
                    if (int.TryParse(f[4], out int mhp)) e.MaxHp = mhp;
                    if (f.Length > 10 && double.TryParse(f[9], NumberStyles.Float, CultureInfo.InvariantCulture, out double x)
                        && double.TryParse(f[10], NumberStyles.Float, CultureInfo.InvariantCulture, out double y))
                    { e.X = x; e.Y = y; e.HasPos = true; }
                }
                break;
            case "UNIT_COMBAT":
                if (f.Length > 3 && bossGuids.Contains(f[2]))
                {
                    if (f[3] == "1") StartFight(f[2], ts);
                    else if (cur != null && cur.BossGuid == f[2]) EndFight(ts, false);
                }
                break;
            case "DEATH":
                if (f.Length > 2)
                {
                    if (cur != null && f[2] == cur.BossGuid) { EndFight(ts, true); return; }
                    if (cur != null && E(f[2]).IsPlayer)
                    {
                        // a dead player leaves the threat table
                        dead.Add(f[2]);
                        pure[f[2]] = 0; sinceAnchor[f[2]] = 0;
                        anchorVal.Remove(f[2]); anchorTime.Remove(f[2]);
                    }
                }
                break;
        }

        // first boss damage starts a fight when no UNIT_COMBAT line was logged
        if (cur == null)
        {
            if ((ev == "SPELL_DMG" && f.Length > 3 && bossGuids.Contains(f[2]))
                || (ev == "SWING" && f.Length > 3 && bossGuids.Contains(f[3])))
                StartFight(ev == "SWING" ? f[3] : f[2], ts);
            if (cur == null) return;
        }
        if (ts - lastBossEvent > 30000) { EndFight(lastBossEvent, false); return; }

        switch (ev)
        {
            case "SPELL_DMG":
                {
                    // target, caster, spellId, amount, mitigation, hitInfo, school, effects
                    if (f.Length < 9) return;
                    string target = f[2], caster = f[3];
                    int spell = int.Parse(f[4]);
                    double amount = double.Parse(f[5], CultureInfo.InvariantCulture);
                    int school = int.TryParse(f[8], out int sc) ? sc : 0;
                    if (target == cur.BossGuid)
                    {
                        lastBossEvent = ts;
                        double mult = sp.Threat.TryGetValue(spell, out var st) ? st.mult : 1;
                        AddThreat(caster, amount * mult, ts, 1 << school);
                    }
                    else if (caster == cur.BossGuid)
                    {
                        lastBossEvent = ts;
                        // Wing Buffet: the server values show -50% threat for each player hit
                        if (spell == WING_BUFFET) Halve(target);
                    }
                    // jets: spell 46855 picks one player every 2 s
                    if (spell == 46855 && E(caster).Name.StartsWith("Shadowflame Jet")) Jet(caster, target, ts);
                    break;
                }
            case "SWING":
                if (f.Length > 4 && f[3] == cur.BossGuid)
                {
                    lastBossEvent = ts;
                    AddThreat(f[2], double.Parse(f[4], CultureInfo.InvariantCulture), ts, 1);
                }
                else if (f.Length > 3 && f[2] == cur.BossGuid) lastBossEvent = ts;
                break;
            case "DMG_SHIELD":
                if (f.Length > 4 && f[3] == cur.BossGuid)
                {
                    int school = f.Length > 5 && int.TryParse(f[5], out int sc2) ? sc2 : 0;
                    AddThreat(f[2], double.Parse(f[4], CultureInfo.InvariantCulture), ts, 1 << school);
                }
                break;
            case "HEAL":
                {
                    // target, caster, spell, amount, crit, periodic: 0.5 per point of effective heal
                    if (f.Length < 6) return;
                    var tgt = E(f[2]);
                    double amount = double.Parse(f[5], CultureInfo.InvariantCulture);
                    double eff = amount;
                    if (tgt.Hp >= 0 && tgt.MaxHp > 0)
                    {
                        eff = Math.Max(0, Math.Min(amount, tgt.MaxHp - tgt.Hp));
                        tgt.Hp = (int)Math.Min(tgt.MaxHp, tgt.Hp + eff);
                    }
                    int spell = int.Parse(f[4]);
                    var info = sp.Get(spell);
                    double mult = sp.Threat.TryGetValue(spell, out var st) ? st.mult : 1;
                    if (InFight(f[2])) AddThreat(f[3], eff * 0.5 * mult, ts, 1 << (info?.School ?? 1));
                    break;
                }
            case "ENERGIZE":
                {
                    // target, caster, spell, powerType, amount, periodic: 0.5 per internal point
                    if (f.Length < 8) return;
                    int pt = int.Parse(f[5]);
                    double amount = double.Parse(f[6], CultureInfo.InvariantCulture);
                    bool periodic = f[7] == "1";
                    if (pt == 0 && periodic) return;   // periodic mana: no threat
                    if (pt < 0) return;                // health
                    AddThreat(f[2], amount * 0.5, ts, 1);
                    break;
                }
            case "SPELL_GO":
                {
                    // item, spell, caster, target, flags, hit, missed
                    if (f.Length < 8) return;
                    int spell = int.Parse(f[3]);
                    string caster = f[4], target = f[5];
                    bool hit = f[7] != "0";
                    bool onBoss = target == cur.BossGuid;
                    bool onFriend = E(target).IsPlayer || IsUnitGuid(E(target).Owner);
                    if (!onBoss && !onFriend && target != "0x0000000000000000") return;
                    if (onBoss && !hit) return;
                    if (sp.Threat.TryGetValue(spell, out var st) && st.flat != 0) AddThreat(caster, st.flat, ts, 1);
                    var info = sp.Get(spell);
                    if (info != null && onBoss)
                    {
                        for (int k = 0; k < 3; k++)
                        {
                            if (info.Effect[k] == SpellData.EFFECT_THREAT) AddThreat(caster, info.Base[k] + 1, ts, 1);
                            if (info.Effect[k] == SpellData.EFFECT_ATTACK_ME) Taunt(caster, ts);
                        }
                    }
                    break;
                }
            case "THREAT":
                {
                    // mobGuid, mobName, source, list
                    if (f.Length < 6 || f[2] != cur.BossGuid) return;
                    Anchor(f[5], ts);
                    break;
                }
        }
    }

    bool InFight(string guid) => cur != null && (E(guid).IsPlayer || IsUnitGuid(E(guid).Owner));

    void StartFight(string bossGuid, long ts)
    {
        if (cur != null) EndFight(ts, false);
        cur = new Fight { Log = logName, BossGuid = bossGuid, Start = ts };
        pure.Clear(); sinceAnchor.Clear(); anchorVal.Clear(); anchorTime.Clear(); dead.Clear(); tempThreat.Clear();
        lastBossEvent = ts;
    }

    public void EndAll() { if (cur != null) EndFight(lastBossEvent, false); }

    void EndFight(long ts, bool killed)
    {
        if (cur == null) return;
        cur.End = ts;
        cur.Killed = killed;
        cur.Scale = scale;
        foreach (var kv in pure) cur.FinalPure[ents[kv.Key].Name] = kv.Value;
        if (cur.End - cur.Start > 20000) Fights.Add(cur);
        cur = null;
    }

    /// threat multiplier of a unit from its auras (stances, forms, Salvation, ...)
    double Mod(Entity e, int schoolMask)
    {
        double m = 1;
        foreach (var a in e.Auras.Keys) m *= sp.ThreatPct(a, schoolMask);
        // passives the client does not show as auras
        if (e.Class == "ROGUE" && !e.Auras.ContainsKey(21184)) m *= sp.ThreatPct(21184, schoolMask);
        return m;
    }

    void AddThreat(string guid, double amount, long ts, int schoolMask = 1, bool raw = false)
    {
        if (!IsUnitGuid(guid) || guid == cur.BossGuid) return;
        var e = E(guid);
        if (!e.IsPlayer && !IsUnitGuid(e.Owner)) return;
        if (dead.Contains(guid)) dead.Remove(guid); // acting again: resurrected
        double t = raw ? amount : amount * Mod(e, schoolMask);
        pure[guid] = Math.Max(0, (pure.TryGetValue(guid, out double v) ? v : 0) + t);
        sinceAnchor[guid] = (sinceAnchor.TryGetValue(guid, out double s) ? s : 0) + t;
    }

    public const int WING_BUFFET = 23339;
    public const double WING_BUFFET_FACTOR = 0.5;

    void Halve(string guid)
    {
        if (pure.ContainsKey(guid)) pure[guid] *= WING_BUFFET_FACTOR;
        if (anchorVal.ContainsKey(guid)) anchorVal[guid] *= WING_BUFFET_FACTOR;
        if (sinceAnchor.ContainsKey(guid)) sinceAnchor[guid] *= WING_BUFFET_FACTOR;
        cur.Buffets++;
    }

    void Taunt(string guid, long ts)
    {
        double top = pure.Values.DefaultIfEmpty(0).Max();
        double mine = pure.TryGetValue(guid, out double v) ? v : 0;
        if (top > mine) AddThreat(guid, top - mine, ts, raw: true);
    }

    double Calib(string guid)
    {
        if (calibDen.TryGetValue(guid, out double d) && d > 2000 && calibNum.TryGetValue(guid, out double n))
            return Math.Clamp(n / d, 0.25, 4);
        return 1;
    }

    /// estimated current threat in server units
    double Estimate(string guid, long ts, out bool anchored, out double age)
    {
        double s = double.IsNaN(scale) ? 1 : scale;
        if (anchorVal.TryGetValue(guid, out double a))
        {
            anchored = true;
            age = (ts - anchorTime[guid]) / 1000.0;
            return a + (sinceAnchor.TryGetValue(guid, out double si) ? si : 0) * s * Calib(guid);
        }
        anchored = false;
        age = double.NaN;
        return (pure.TryGetValue(guid, out double p) ? p : 0) * s * Calib(guid);
    }

    void Anchor(string list, long ts)
    {
        cur.Anchors++;
        foreach (var entry in list.Split(';', StringSplitOptions.RemoveEmptyEntries))
        {
            var p = entry.Split(':');
            if (p.Length < 3 || !double.TryParse(p[2], NumberStyles.Float, CultureInfo.InvariantCulture, out double srv)) continue;
            if (!byName.TryGetValue(p[0], out string guid)) continue;
            double model = pure.TryGetValue(guid, out double m) ? m : 0;
            double since = sinceAnchor.TryGetValue(guid, out double si) ? si : 0;
            double s = double.IsNaN(scale) ? 1 : scale;
            bool had = anchorVal.TryGetValue(guid, out double prev);
            double age = had ? (ts - anchorTime[guid]) / 1000.0 : double.NaN;
            double pred = had ? prev + since * s * Calib(guid) : model * s * Calib(guid);
            cur.Samples.Add(new Sample
            {
                Time = T(ts), Name = p[0], Server = srv, Pure = model * s, Anchored = pred, Age = age,
                Gain = had ? srv - prev : double.NaN, PredGain = had ? since * s * Calib(guid) : double.NaN,
            });
            // Score first, then learn from this sample. Otherwise its server value
            // leaks into the very prediction being measured.
            if (model > 500 && srv > 0) { scaleNum += srv; scaleDen += model; scale = scaleNum / scaleDen; }
            if (had && age < 3)
            {
                // per-player correction of the model increment (talents, unknown modifiers)
                double dSrv = srv - prev;
                if (since * s > 50 && dSrv >= 0) { calibNum[guid] = (calibNum.TryGetValue(guid, out double cn) ? cn : 0) + dSrv; calibDen[guid] = (calibDen.TryGetValue(guid, out double cd) ? cd : 0) + since * s; }
                if (dSrv < -0.2 * prev && prev > 1000) cur.Drops.Add($"{T(ts):F1}s {p[0]} {prev:F0} -> {srv:F0}");
            }
            anchorVal[guid] = srv;
            anchorTime[guid] = ts;
            sinceAnchor[guid] = 0;
        }
    }

    void Jet(string jet, string victim, long ts)
    {
        var table = new List<(string name, double threat, bool anchored)>();
        foreach (var guid in pure.Keys.Union(anchorVal.Keys))
        {
            var e = E(guid);
            if (!e.IsPlayer || dead.Contains(guid)) continue;
            double est = Estimate(guid, ts, out bool anch, out _);
            table.Add((e.Name, est, anch));
        }
        table.Sort((a, b) => b.threat.CompareTo(a.threat));
        var ve = E(victim);
        int rank = table.FindIndex(r => r.name == ve.Name) + 1;
        double vest = rank > 0 ? table[rank - 1].threat : 0;
        Estimate(victim, ts, out _, out double age);
        var hit = new JetHit
        {
            Time = T(ts), Jet = jet, Victim = ve.Name, Class = ve.Class, Rank = rank, Players = table.Count,
            Est = vest, Top = table.Count > 0 ? table[0].threat : 0, AnchorAge = age, Table = table,
            First = !cur.Jets.Any(j => j.Jet == jet),
        };
        // distance from the jet (its last logged position) to every living player with a position
        var je = E(jet);
        if (je.HasPos && ve.HasPos)
        {
            var dists = new List<(string name, double d)>();
            foreach (var e in ents.Values)
            {
                if (!e.IsPlayer || !e.HasPos || dead.Contains(e.Guid) || !pure.ContainsKey(e.Guid)) continue;
                dists.Add((e.Name, Math.Sqrt((e.X - je.X) * (e.X - je.X) + (e.Y - je.Y) * (e.Y - je.Y))));
            }
            dists.Sort((a, b) => a.d.CompareTo(b.d));
            hit.DistRank = dists.FindIndex(x => x.name == ve.Name) + 1;
            hit.NPos = dists.Count;
            if (hit.DistRank > 0) hit.Dist = dists[hit.DistRank - 1].d;
        }
        // distance to the boss
        var be = E(cur.BossGuid);
        if (be.HasPos && ve.HasPos)
        {
            var bd = new List<(string name, double d)>();
            foreach (var e in ents.Values)
            {
                if (!e.IsPlayer || !e.HasPos || dead.Contains(e.Guid) || !pure.ContainsKey(e.Guid)) continue;
                bd.Add((e.Name, Math.Sqrt((e.X - be.X) * (e.X - be.X) + (e.Y - be.Y) * (e.Y - be.Y))));
            }
            bd.Sort((a, b) => a.d.CompareTo(b.d));
            hit.BossDistRank = bd.FindIndex(x => x.name == ve.Name) + 1;
            hit.BossNPos = bd.Count;
            var tIdx = new Dictionary<string, int>();
            for (int i = 0; i < table.Count; i++) tIdx[table[i].name] = i;
            for (int i = 0; i < bd.Count; i++)
            {
                if (!tIdx.TryGetValue(bd[i].name, out int ti)) continue;
                double tp = table.Count > 1 ? ti / (double)(table.Count - 1) : 0;
                double dp = bd.Count > 1 ? i / (double)(bd.Count - 1) : 0;
                hit.Cands.Add((bd[i].name, tp, dp, bd[i].d));
                if (bd[i].name == ve.Name) { hit.VictimTp = tp; hit.VictimDp = dp; hit.VictimYd = bd[i].d; }
            }
        }
        // lowest of its class?
        var sameClass = table.Where(t => byName.TryGetValue(t.name, out var g) && E(g).Class == ve.Class).ToList();
        hit.LowestOfClass = sameClass.Count > 1 && sameClass.Last().name == ve.Name;
        hit.ClassCount = sameClass.Count;
        cur.Jets.Add(hit);
    }
}

// =============================================================================
// Report
// =============================================================================
static class Report
{
    static double MaxAt(List<(Fight f, Sample s)> all, Fight f, double t) =>
        all.Where(x => x.f == f && Math.Abs(x.s.Time - t) < 0.05).Select(x => x.s.Server).DefaultIfEmpty(1).Max();

    static string Pct(double v) => (100 * v).ToString("F0", CultureInfo.InvariantCulture) + "%";

    public static void Write(StringBuilder r, StringBuilder jets, StringBuilder acc, List<Fight> fights, SpellData sp)
    {
        var inv = CultureInfo.InvariantCulture;
        var used = fights.Where(f => !f.Duplicate).ToList();
        r.AppendLine("=== Threat rebuild: " + used.Count + " fights (" + fights.Count(f => f.Duplicate) + " duplicate logs of the same kill skipped)");
        r.AppendLine();

        var allSamples = new List<(Fight f, Sample s)>();
        foreach (var f in used)
        {
            r.AppendLine($"--- {f.Log}  {DateTimeOffset.FromUnixTimeMilliseconds(f.Start).ToLocalTime():yyyy-MM-dd HH:mm:ss}  {(f.End - f.Start) / 1000.0:F0} s  {(f.Killed ? "kill" : "wipe/reset")}  anchors {f.Anchors}  jets {f.Jets.Count}  scale {f.Scale.ToString("F3", inv)}");
            foreach (var s in f.Samples)
            {
                allSamples.Add((f, s));
                acc.AppendLine(string.Join(",", f.Log, f.Start, s.Time.ToString("F1", inv), s.Name, "",
                    s.Server.ToString("F0", inv), s.Pure.ToString("F0", inv), s.Anchored.ToString("F0", inv),
                    double.IsNaN(s.Age) ? "" : s.Age.ToString("F1", inv)));
            }
            if (f.Drops.Count > 0) r.AppendLine("  server threat drops (>20% between anchors): " + string.Join("; ", f.Drops.Take(12)) + (f.Drops.Count > 12 ? " ..." : ""));
        }
        r.AppendLine();

        // accuracy
        r.AppendLine("=== Accuracy against the server values (before each correction)");
        void Line(string label, IEnumerable<double> errs)
        {
            var e = errs.OrderBy(x => x).ToList();
            if (e.Count == 0) { r.AppendLine($"  {label}: no data"); return; }
            r.AppendLine($"  {label}: n={e.Count}  median {Pct(e[e.Count / 2])}  75th pct {Pct(e[(int)(e.Count * 0.75)])}  90th pct {Pct(e[(int)(e.Count * 0.9)])}");
        }
        var late = allSamples.Where(x => x.s.Time > 15 && x.s.Server > 500).ToList();
        Line("pure model, whole fight, no correction (|model - server| / server)", late.Select(x => Math.Abs(x.s.Pure - x.s.Server) / x.s.Server));
        Line("1-3 s after a correction (|predicted - server| / server)", late.Where(x => x.s.Age >= 0.9 && x.s.Age <= 3).Select(x => Math.Abs(x.s.Anchored - x.s.Server) / x.s.Server));
        Line("gain since the last correction, 1-3 s later (|predicted gain - real gain| / real gain, real gain > 300)",
            late.Where(x => x.s.Age >= 0.9 && x.s.Age <= 3 && x.s.Gain > 300).Select(x => Math.Abs(x.s.PredGain - x.s.Gain) / x.s.Gain));
        Line("gain over 5-15 s without a correction (players dropping out of the top 10 and back)",
            late.Where(x => x.s.Age >= 5 && x.s.Age <= 15 && x.s.Gain > 300).Select(x => Math.Abs(x.s.PredGain - x.s.Gain) / x.s.Gain));
        Line("bottom half of each table only, 1-3 s after a correction", late.Where(x => x.s.Age >= 0.9 && x.s.Age <= 3 && x.s.Server < 0.5 * MaxAt(allSamples, x.f, x.s.Time)).Select(x => Math.Abs(x.s.Anchored - x.s.Server) / x.s.Server));
        Line("bottom half of each table only, pure model", late.Where(x => x.s.Server < 0.5 * MaxAt(allSamples, x.f, x.s.Time)).Select(x => Math.Abs(x.s.Pure - x.s.Server) / x.s.Server));
        r.AppendLine();

        // per player: pure model vs server at the end of each fight, ratio
        r.AppendLine("=== Per player: pure model / server (median over samples after 15 s; 1.00 = perfect, needs a talent/gear factor otherwise)");
        foreach (var g in late.GroupBy(x => x.s.Name).OrderByDescending(g => g.Count()).Take(40))
        {
            var ratios = g.Select(x => x.s.Pure / x.s.Server).OrderBy(x => x).ToList();
            var anch = g.Where(x => x.s.Age >= 0.9 && x.s.Age <= 3).Select(x => Math.Abs(x.s.Anchored - x.s.Server) / x.s.Server).OrderBy(x => x).ToList();
            r.AppendLine($"  {g.Key,-16} samples {g.Count(),4}  model/server {ratios[ratios.Count / 2].ToString("F2", inv)}  (p10 {ratios[ratios.Count / 10].ToString("F2", inv)}, p90 {ratios[ratios.Count * 9 / 10].ToString("F2", inv)})  corrected error {(anch.Count > 0 ? Pct(anch[anch.Count / 2]) : "-")}");
        }
        r.AppendLine();

        // jets
        r.AppendLine("=== Shadowflame Jet targets (spell 46855, one player every 2 s per jet) and their estimated rank");
        r.AppendLine("    rank 1 = highest threat; percentile 0 = top, 100 = bottom of the living players");
        var allJets = used.SelectMany(f => f.Jets.Select(j => (f, j))).Where(x => x.j.Rank > 0).ToList();
        foreach (var (f, j) in allJets)
        {
            double pc = j.Players > 1 ? (j.Rank - 1) / (double)(j.Players - 1) : 0;
            jets.AppendLine(string.Join(",", f.Log, f.Start, j.Time.ToString("F1", inv), j.Jet, j.Victim, j.Class, j.Rank, j.Players,
                (100 * pc).ToString("F0", inv), j.Est.ToString("F0", inv), j.Top.ToString("F0", inv),
                double.IsNaN(j.AnchorAge) ? "" : j.AnchorAge.ToString("F1", inv),
                j.First ? "1" : "0", j.DistRank, j.NPos, double.IsNaN(j.Dist) ? "" : j.Dist.ToString("F1", inv)));
        }
        if (allJets.Count == 0) { r.AppendLine("  no jet hits found"); return; }

        void Block(string label, List<(Fight f, JetHit j)> set)
        {
            if (set.Count == 0) return;
            var pcs = set.Select(x => x.j.Players > 1 ? (x.j.Rank - 1) / (double)(x.j.Players - 1) : 0).ToList();
            r.AppendLine($"  {label}: {set.Count} hits in {set.Select(x => x.f).Distinct().Count()} fights");
            r.AppendLine($"    threat: mean percentile {(100 * pcs.Average()).ToString("F0", inv)} (random: 50)");
            int[] q = new int[4];
            foreach (var p in pcs) q[Math.Min(3, (int)(p * 4))]++;
            r.AppendLine($"    by quarter of the threat table: top {q[0]}, 2nd {q[1]}, 3rd {q[2]}, bottom {q[3]}  (random: {(set.Count / 4.0).ToString("F1", inv)} each)");
            int inTop10 = set.Count(x => x.j.Rank <= 10);
            double expTop10 = set.Sum(x => Math.Min(10, x.j.Players) / (double)x.j.Players);
            r.AppendLine($"    victim in the estimated top 10: {inTop10} (random: {expTop10.ToString("F1", inv)})");
            var withPos = set.Where(x => x.j.DistRank > 0).ToList();
            if (withPos.Count > 0)
            {
                int nearest = withPos.Count(x => x.j.DistRank == 1);
                int near3 = withPos.Count(x => x.j.DistRank <= 3);
                double expNear = withPos.Sum(x => 1.0 / x.j.NPos), expNear3 = withPos.Sum(x => Math.Min(3, x.j.NPos) / (double)x.j.NPos);
                var dpc = withPos.Select(x => x.j.NPos > 1 ? (x.j.DistRank - 1) / (double)(x.j.NPos - 1) : 0).Average();
                var dists = withPos.Select(x => x.j.Dist).OrderBy(x => x).ToList();
                r.AppendLine($"    distance to the jet (positions known for {withPos.Count}): nearest player {nearest} (random {expNear.ToString("F1", inv)}), among 3 nearest {near3} (random {expNear3.ToString("F1", inv)}), mean distance percentile {(100 * dpc).ToString("F0", inv)}, median distance {dists[dists.Count / 2].ToString("F1", inv)} yd");
            }
            var withBoss = set.Where(x => x.j.BossDistRank > 0).ToList();
            if (withBoss.Count > 0)
            {
                var bpc = withBoss.Select(x => x.j.BossNPos > 1 ? (x.j.BossDistRank - 1) / (double)(x.j.BossNPos - 1) : 0).ToList();
                int[] bq = new int[4];
                foreach (var p in bpc) bq[Math.Min(3, (int)(p * 4))]++;
                r.AppendLine($"    distance to the boss ({withBoss.Count} with positions): mean percentile {(100 * bpc.Average()).ToString("F0", inv)} (0 = nearest, 100 = farthest; random 50), by quarter near→far {bq[0]}/{bq[1]}/{bq[2]}/{bq[3]}");
                // threat vs distance: among far players only (outer half), is the victim still low on threat?
                var far = withBoss.Where(x => x.j.BossNPos > 1 && (x.j.BossDistRank - 1) / (double)(x.j.BossNPos - 1) >= 0.5).ToList();
                if (far.Count > 0)
                    r.AppendLine($"    victims in the outer half (far from the boss): {far.Count}, their threat percentile mean {(100 * far.Average(x => x.j.Players > 1 ? (x.j.Rank - 1) / (double)(x.j.Players - 1) : 0)).ToString("F0", inv)}");
            }
            // conditional baselines: compare the victim with the players at a similar distance
            // (same boss-distance quarter) on threat, and at a similar threat (same threat
            // quarter) on distance
            var cs = set.Where(x => !double.IsNaN(x.j.VictimTp) && x.j.Cands.Count > 4).ToList();
            if (cs.Count > 0)
            {
                double vT = 0, bT = 0, vD = 0, bD = 0; int nT = 0, nD = 0;
                int farthest = 0; double expFarthest = 0;
                var vYd = new List<double>(); var allYd = new List<double>();
                foreach (var (f, j) in cs)
                {
                    int dq = Math.Min(3, (int)(j.VictimDp * 4)), tq = Math.Min(3, (int)(j.VictimTp * 4));
                    var sameD = j.Cands.Where(c => Math.Min(3, (int)(c.dp * 4)) == dq).ToList();
                    var sameT = j.Cands.Where(c => Math.Min(3, (int)(c.tp * 4)) == tq).ToList();
                    if (sameD.Count > 1) { vT += j.VictimTp; bT += sameD.Average(c => c.tp); nT++; }
                    if (sameT.Count > 1) { vD += j.VictimDp; bD += sameT.Average(c => c.dp); nD++; }
                    if (j.VictimDp >= 0.999) farthest++;
                    expFarthest += 1.0 / j.Cands.Count;
                    vYd.Add(j.VictimYd);
                    allYd.AddRange(j.Cands.Select(c => c.yd));
                }
                vYd.Sort(); allYd.Sort();
                r.AppendLine($"    threat percentile, victim vs players at a similar boss distance: {(100 * vT / nT).ToString("F0", inv)} vs {(100 * bT / nT).ToString("F0", inv)} (n={nT})");
                r.AppendLine($"    boss distance percentile, victim vs players with a similar threat: {(100 * vD / nD).ToString("F0", inv)} vs {(100 * bD / nD).ToString("F0", inv)} (n={nD})");
                r.AppendLine($"    farthest player from the boss: {farthest} of {cs.Count} (random {expFarthest.ToString("F1", inv)}); victim distance to the boss: median {vYd[vYd.Count / 2].ToString("F0", inv)} yd, 10th pct {vYd[vYd.Count / 10].ToString("F0", inv)} yd (all players: median {allYd[allYd.Count / 2].ToString("F0", inv)} yd)");
            }
            var fromBottom = set.Select(x => x.j.Players - x.j.Rank).ToList();
            r.AppendLine($"    places from the bottom of the table: last {fromBottom.Count(v => v == 0)}, within 2 of last {fromBottom.Count(v => v <= 2)}, within 5 {fromBottom.Count(v => v <= 5)} (random: {set.Sum(x => 1.0 / x.j.Players).ToString("F1", inv)} / {set.Sum(x => Math.Min(3, x.j.Players) / (double)x.j.Players).ToString("F1", inv)} / {set.Sum(x => Math.Min(6, x.j.Players) / (double)x.j.Players).ToString("F1", inv)})");
            var cls = set.Where(x => x.j.ClassCount > 1).ToList();
            r.AppendLine($"    lowest estimated threat of its own class: {cls.Count(x => x.j.LowestOfClass)} of {cls.Count} (random: {cls.Sum(x => 1.0 / x.j.ClassCount).ToString("F1", inv)})");
        }
        Block("all 46855 hits", allJets);
        Block("first hit of each jet only", allJets.Where(x => x.j.First).ToList());
        int anchoredVictims = allJets.Count(x => !double.IsNaN(x.j.AnchorAge) && x.j.AnchorAge < 5);
        r.AppendLine($"  victims with a server value less than 5 s old: {anchoredVictims} of {allJets.Count}; the others are model-only estimates");
        r.AppendLine("  victims by class: " + string.Join(", ", allJets.GroupBy(x => x.j.Class).OrderByDescending(g => g.Count()).Select(g => $"{(g.Key == "" ? "?" : g.Key)} {g.Count()}")));
        r.AppendLine();
        r.AppendLine("  first jets of each fight, with the estimated table (* = has a server anchor):");
        foreach (var f in used)
        {
            foreach (var j in f.Jets.Where(j => j.Rank > 0).Take(3))
            {
                r.AppendLine($"  {f.Log} +{j.Time:F1}s  {j.Victim} ({j.Class}) rank {j.Rank}/{j.Players}");
                r.AppendLine("     " + string.Join("  ", j.Table.Select((t, i) => $"{i + 1}.{t.name}{(t.anchored ? "*" : "")} {t.threat:F0}")));
            }
        }
    }
}
