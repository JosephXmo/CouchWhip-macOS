"""Summarize labeled captures, preserving raw report transitions and their timing."""
import argparse
import json
from pathlib import Path


def summarize(path):
    records = [json.loads(line) for line in path.read_text().splitlines() if line.strip()]
    if not records or records[0].get("event") != "ready":
        raise ValueError(f"{path}: no ready marker")
    label = records[0]["button"]
    print(f"{path.name} — {label}")
    previous = {}
    transitions = 0
    reports = 0
    for event in records:
        if event.get("event") == "disconnected":
            print("  device disconnected")
            previous.clear()
        if event.get("event") != "report":
            continue
        if event["button"] != label:
            raise ValueError("mixed labels within capture")
        report_id = event["id"]
        raw = bytes.fromhex(event["hex"])
        reports += 1
        if raw == previous.get(report_id):
            continue
        previous[report_id] = raw
        transitions += 1
        detail = ""
        if report_id == 1:
            # This descriptor specifies three little-endian 16-bit array slots.
            payload = raw[1:] if len(raw) == 7 and raw[0] == 1 else raw
            if len(payload) == 6:
                slots = [int.from_bytes(payload[i:i+2], "little") for i in (0, 2, 4)]
                detail = f"   slots={slots}"
        print(f"  {event['ms']:10.3f} ms  id={report_id}  {raw.hex(' ')}{detail}")
    print(f"  {reports} raw reports, {transitions} transitions")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("captures", nargs="+", type=Path)
    for capture in parser.parse_args().captures:
        summarize(capture)
