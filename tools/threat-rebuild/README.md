# ThreatRebuild

Rebuilds every player's threat on **Firemaw** from ChronicleCompanion logs
(`CustomData\Chronicle_*_BlackwingLair_*.txt`), checks it against the server's
own threat answers that the addon logs (`THREAT` lines: the server's top 9
plus the player who asked, about once a second), and looks at which players
the **Shadowflame Jets** pick.

From this directory (paths are examples, quote paths containing spaces):

```sh
dotnet run ThreatRebuild.cs -- --sql /path/to/server-tables /path/to/Chronicle_Player_BlackwingLair_YYYY-MM-DD.txt
```

Several logs can be given at once (all BWL logs: every Firemaw fight is used,
and the same kill logged by two characters of the same raid is counted once).
Requires `--sql <dir>` containing **both** `tw_world_spell_template.sql` and
`tw_world_spell_threat.sql`, exported in the formats described below. These
external server tables are not included in this repository. No local OctoSim
installation or Windows-specific path is assumed.

Options: `--out <dir>` (default `out` in the current directory), `--boss <name>`,
`--help`. Needs the .NET 10 SDK (single-file `dotnet run`, no packages).
This is an offline analysis tool, not loaded by the addon. SQL is parsed as
text, not executed. Use trusted, well-formed inputs: this is not a general SQL
or malformed-log parser. Reports overwrite the three output files and contain
player names and log filenames; keep them private. CSV text is not sanitized
for spreadsheet formulas, and names/filenames containing commas are unsupported.

Expected SQL dump formats: `spell_threat` uses single-line
``INSERT INTO `spell_threat` VALUES (...),(...);`` statements in table column
order (entry, Threat, multiplier, ap_bonus). `spell_template` uses named-column
``INSERT INTO `spell_template` (`entry`, ...) VALUES`` headers with tuples on
the same line or one tuple per following line. Other SQL layouts are unsupported.

Output in `out\`:
- `report.txt`: fights, accuracy, per-player model/server ratio, jet analysis,
  and the estimated full threat table at the first jets of each fight
- `jets.csv`: one row per jet hit (victim, estimated rank, distances)
- `accuracy.csv`: one row per server value (server, pure model, corrected prediction)

## Model

Replayed in log order, per player (pets apart), from the boss's
`UNIT_COMBAT 1` to its death / reset:

| Source | Threat |
| --- | --- |
| damage to the boss (`SPELL_DMG`, `SWING`, `DMG_SHIELD`) | amount × spell multiplier (`spell_threat`, e.g. Maul / Swipe 1.75) |
| abilities (`SPELL_GO` that hit the boss, or buffs cast on a friend) | flat `spell_threat` value (Sunder 261, Revenge 355, Heroic Strike 175, blessings 26–60, ...) and `SPELL_EFFECT_THREAT` (63) base points (Feint negative) |
| Taunt-like effects (`SPELL_EFFECT_ATTACK_ME`, 114) | threat raised to the top of the table |
| healing (`HEAL`) | 0.5 × effective heal (overheal removed with the target's health from `UNIT_STATE`) |
| power gains (`ENERGIZE`) | 0.5 per internal point (rage ×10: 5 per rage, energy and direct mana 0.5); periodic mana gives none (server code, see OctoSim HANDOFF.md) |
| Fade-like auras (`SPELL_AURA_MOD_TOTAL_THREAT`, 136) | added while the aura is up |
| Wing Buffet (23339) hit | threat × 0.5 (the server values show exactly −50%) |
| death | threat reset to 0 |

Multipliers come from the auras each player has (`BUFF_ADD` / `BUFF_REM`,
re-synced by every `UNIT_INFO` aura list): every `SPELL_AURA_MOD_THREAT` (10)
effect of `spell_template`, for the school of the action — stances, forms,
Righteous Fury, Blessing of Salvation, ... — plus the rogue passive 21184.
Healing and power gains count against one enemy (Firemaw is alone).

Two corrections, both learnt **online** (only from earlier data):
- a global scale (server units / model units, fitted on the totals; 0.86–1.10
  per fight);
- a per-player factor from the gains between two server values (talents such
  as Defiance, gear, anything the model misses), clamped to 0.25–4.

Every server value then resets the player's estimate (the "correction"); between
two of them the estimate moves with the model.

## Historical accuracy (16 fights, 2026-10-25 → 2026-11-19 logs)

These figures and the jet observations below were reported by the original
upstream author. The logs and SQL data are not included, so they have not been
reproduced here. This port scores predictions before learning the current
sample's scale, fixing a look-ahead in the original measurement; the historical
figures must not be treated as validation of the corrected implementation.
Calibration accumulates across fights within each input log, not across logs.

Measured against each server value *before* using it:

| | median | 75th pct | 90th pct |
| --- | --- | --- | --- |
| pure model, no correction at all (value) | 16% | 28% | 42% |
| pure model, bottom half of the visible table | 12% | 25% | 45% |
| predicted gain 1–3 s after a correction | 8% | 15% | 37% |
| predicted gain over 5–15 s without a correction | 12% | 25% | 41% |

Per player, the pure model / server ratio is usually stable within ±10% but
ranges from 0.7 to 1.6 between players (talents and modifiers not in the log).
Players who never appear in the visible top 10 — the bottom of the table —
are never corrected: their values carry the pure model's error (about ±15–25%).
Ranks near the bottom, where values are close together, are therefore
uncertain by a few places; "the very last" cannot be told apart reliably.

## Shadowflame Jets

Each jet is a creature that appears on a player (its first logged position
is about 1 yd from its first victim) and fires spell **46855** at one player
every 2 s, then pulses (46856) around it. The 46855 victim is used as "the
player the jet picked" (proxy; the spawn itself is not a logged cast).

On 107 jets (392 hits) in 15 fights:
- only 8 jets picked a player in the server's **exact** top 10 (random: 36);
- victims are far from Firemaw: 81 of 107 in the farthest quarter, the
  farthest player 27 times (random 3.6), rarely closer than 15 yd;
- victims are low on the estimated threat table (bottom quarter 66 of 107),
  but only 7 were the very last.

Compared with players at a similar distance from the boss, victims still
have lower threat (percentile 74 vs 61); compared with players at a similar
threat, they are much farther away (84 vs 62). Distance (not being in melee /
in front) explains most of it; a smaller extra pull toward low threat
remains but can also come from who stands far (healers, paladins: 232 of the
392 hits). The data does not support a strict "lowest threat player" rule.

## Limits

- The bottom of the table is model-only (see Accuracy).
- Attack power bonuses of `spell_threat` (`ap_bonus`) are ignored (all 0 in
  the table anyway); talents are only covered by the per-player factor, which
  needs the player to appear in the visible top 10 at least twice.
- Positions come from Ursol `UNIT_STATE` lines (polled every second; the
  boss's own position is its last logged one).
- Only what the logging client saw is in the log (200 yd).
- Spell lists (`spell_template`, `spell_threat`) are the tortoise-wow tables
  copied by OctoSim; OctoWoW may differ slightly (e.g. Salvation).

## Synthetic smoke test

With Python 3 and the .NET 10 SDK on PATH:

```sh
python3 smoke_test.py
```

The test creates temporary synthetic SQL/log inputs, checks CLI errors, runs a
fight with damage, server anchors, Wing Buffet and a jet, and checks generated
reports. It does not validate real raid accuracy, the completeness of server
spell data, or every event type. It needs no real log or SQL fixtures.
