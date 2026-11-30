"""Replay the physical RC003 fixtures through the built Agent and its signed extension."""
from pathlib import Path
import argparse
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("app", type=Path)
args = parser.parse_args()
agent = args.app / "Contents/Helpers/RemoConAgent.app/Contents/MacOS/RemoConAgent"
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
        run = subprocess.run([agent, "--decode-rc003"], stdin=stream, capture_output=True, text=True, timeout=20)
    if run.returncode or run.stdout.splitlines() != expected:
        raise SystemExit(f"{source.name}: {run.returncode} {run.stderr} {run.stdout}")
    print(f"{source.name}: {len(expected)} edges verified")
