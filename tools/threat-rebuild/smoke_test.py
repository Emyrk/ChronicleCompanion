"""Synthetic CLI/replay smoke test. Requires Python 3 and .NET 10 on PATH."""
import csv
from pathlib import Path
import shutil
import subprocess
import tempfile


with tempfile.TemporaryDirectory(prefix="threat-rebuild-") as directory:
    root = Path(directory)
    source = root / "ThreatRebuild.cs"
    shutil.copyfile(Path(__file__).with_name(source.name), source)

    def run(*args, success=True):
        result = subprocess.run(
            ["dotnet", "run", str(source), "--", *map(str, args)],
            cwd=root, capture_output=True, text=True, timeout=120,
        )
        assert (result.returncode == 0) == success, result.stdout + result.stderr
        return result.stdout + result.stderr

    assert "usage:" in run("--help")
    assert "Provide --sql" in run(success=False)
    for option in ("--sql", "--out", "--boss"):
        assert "Missing value" in run(option, success=False)
    assert "Unknown option" in run("--unknown", success=False)
    assert "Input file not found" in run("--sql", root, root / "absent.txt", success=False)
    assert not (root / "out").exists()

    # Match the two deliberately narrow SQL dump layouts accepted by the tool.
    (root / "tw_world_spell_threat.sql").write_text(
        "INSERT INTO `spell_threat` VALUES (1,0,1,0);\n", encoding="utf-8")
    columns = ["entry", "school", "name"] + [
        f"{field}{k}" for k in range(1, 4)
        for field in ("effect", "effectApplyAuraName", "effectBasePoints", "effectMiscValue")
    ]
    (root / "tw_world_spell_template.sql").write_text(
        "INSERT INTO `spell_template` (" + ",".join(f"`{c}`" for c in columns)
        + ") VALUES\n(1,0,'Synthetic'," + ",".join(["0"] * 12) + ");\n",
        encoding="utf-8",
    )
    player, boss, jet = "0x0000000000000001", "0xF130000000000001", "0xF130000000000002"
    lines = [
        f"1000000|COMBATANT_INFO|{player}|Tester|WARRIOR",
        f"1000000|UNIT_INFO|{boss}|0|Firemaw|0|0x0000000000000000||0",
        f"1000000|UNIT_INFO|{jet}|0|Shadowflame Jet|0|0x0000000000000000||0",
        f"1000000|UNIT_COMBAT|{boss}|1",
        f"1001000|SPELL_DMG|{boss}|{player}|1|1000|0|0|0",
        f"1002000|THREAT|{boss}|Firemaw|Tester|Tester:1:2000",
        f"1003000|SWING|{player}|{boss}|1000",
        f"1004000|THREAT|{boss}|Firemaw|Tester|Tester:1:4000",
        f"1005000|SPELL_DMG|{player}|{boss}|23339|10|0|0|0",
        f"1006000|SPELL_DMG|{player}|{jet}|46855|10|0|0|0",
        f"1021000|DEATH|{boss}",
    ]
    log = root / "synthetic.txt"
    log.write_text("\n".join(lines) + "\n", encoding="utf-8")
    output = root / "reports"
    text = run("--sql", root, "--out", output, log)
    assert "spell_template: 1 spells, spell_threat: 1" in text
    report = (output / "report.txt").read_text(encoding="utf-8")
    assert "1 fights" in report and "kill" in report and "jets 1" in report
    with (output / "accuracy.csv").open(newline="", encoding="utf-8") as stream:
        samples = list(csv.DictReader(stream))
    # First prediction must not learn a scale of 2 from its own server answer.
    assert [row["pure_model"] for row in samples] == ["1000", "4000"], samples
    assert [row["anchored_pred"] for row in samples] == ["1000", "4000"], samples
    with (output / "jets.csv").open(newline="", encoding="utf-8") as stream:
        jets = list(csv.DictReader(stream))
    assert len(jets) == 1 and jets[0]["victim"] == "Tester", jets
    assert jets[0]["est_threat"] == "2000", jets  # Wing Buffet halves anchor.
    assert jets[0]["est_rank"] == "1", jets
    print("ThreatRebuild synthetic smoke test passed")
