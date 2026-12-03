"""Replay the physical RC003 fixtures through the built Agent and its signed extension."""
from pathlib import Path
import argparse
import json
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("app", type=Path)
args = parser.parse_args()
agent = args.app / "Contents/Helpers/ServiceAgent.app/Contents/MacOS/ServiceAgent"
fixtures = Path(__file__).resolve().parents[1] / "Fixtures/RC003"
cases = {
    "up": "up", "down": "down", "left": "left", "right": "right", "select": "select",
    "back": "back", "home": "home", "volume-up": "volumeUp", "volume-down": "volumeDown",
    "menu": "menu", "tv": "tv", "voice-control": "voice", "power-control": "power",
}
for name, button in cases.items():
    buttons = ["up", button, "up"] if name.endswith("-control") else [button, button]
    expected = [f"{key} {edge}" for key in buttons for edge in ["down", "up"]]
    source = fixtures / f"{name}-confirmed.jsonl"
    with source.open() as stream:
        run = subprocess.run([agent, "--decode-hid"], stdin=stream, capture_output=True, text=True, timeout=20)
    if run.returncode or run.stdout.splitlines() != expected:
        raise SystemExit(f"{source.name}: {run.returncode} {run.stderr} {run.stdout}")
    print(f"{source.name}: {len(expected)} edges verified")

# Interleave vendor reports, a repeated snapshot and a two-key transition.
# EOF while a key is held must produce its final release.
rows = [{"event": "ready", "vid": 0x2717, "pid": 0x32b8}]
for report_id, hex_bytes in [
    (1, "01000052000000"), (6, "06" + "fe" * 120), (1, "01000052000000"),
    (1, "520050000000"), (8, "08"), (1, "500000000000"),
]:
    rows.append({"event": "report", "id": report_id, "hex": hex_bytes})
run = subprocess.run([agent, "--decode-rc003"], input="".join(json.dumps(row) + "\n" for row in rows),
                     capture_output=True, text=True, timeout=20)
expected = ["up down", "left down", "up up", "left up"]
if run.returncode or run.stdout.splitlines() != expected:
    raise SystemExit(f"Mixed report replay failed: {run.stderr} {run.stdout}")
print("Mixed and repeated snapshots, vendor reports and EOF release verified")

# Selection must depend on the device header. An unknown product cannot borrow the installed decoder.
rows[0]["pid"] = 0
run = subprocess.run([agent, "--decode-hid"], input=json.dumps(rows[0]) + "\n",
                     capture_output=True, text=True, timeout=20)
if run.returncode == 0 or "No bundled hidDecoder" not in run.stderr:
    raise SystemExit(f"Unexpected result for an unmatched device: {run.stderr} {run.stdout}")
print("Unmatched device rejected")
