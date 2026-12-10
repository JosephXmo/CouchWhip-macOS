"""Replay the two PonyBoy takes and transport edge cases through the signed provider."""
import argparse
import json
from pathlib import Path
import subprocess
import wave

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("app", type=Path)
agent = parser.parse_args().app / "Contents/Helpers/ServiceAgent.app/Contents/MacOS/ServiceAgent"
fixtures = Path(__file__).resolve().parents[1] / "Fixtures/RC003/2026-12-07-atvv"
rows = [json.loads(line) for line in (fixtures / "timeline.jsonl").read_text().splitlines()]


def verify(name, records, expected):
    stream = "".join(json.dumps(row) + "\n" for row in records)
    result = subprocess.run([agent, "--decode-gatt-pcm"], input=stream.encode(), capture_output=True, timeout=90)
    if result.returncode or result.stdout != expected:
        raise SystemExit(f"{name} failed ({result.returncode}, {len(result.stdout)} bytes): {result.stderr.decode()}")
    print(f"{name}: {len(expected) // 2} samples verified", flush=True)


def reference(take, frames):
    with wave.open(str(fixtures / f"voice-{take}.wav")) as source:
        assert (source.getnchannels(), source.getsampwidth(), source.getframerate(), source.getnframes()) == (1, 2, 16000, frames)
        return source.readframes(frames)


one = reference(1, 60240)
two = reference(2, 58560)
verify("two takes", rows, one + two)
notifications = [r for r in rows if r["event"] == "notification"]
capability, start, audio = notifications[:3]
prefix = [rows[0], capability, start]
stop = next(r for r in notifications if r["hex"] == "0002")
first = dict(audio, hex=audio["hex"][:26])
rest = dict(audio, hex=audio["hex"][26:])
verify("split frame and short tail", prefix + [first, rest, first, stop, rest], one[:480])
verify("reported loss and restart", prefix + [first, {"event": "gap"}, rest, audio, start, audio], one[:480])
verify("disconnect in partial frame", prefix + [audio, first, {"event": "disconnect"}, rest], one[:480])
verify("failed callback cannot restart the stream",
       prefix + [first, dict(start, error="unavailable"), audio, start, audio], one[:480])
