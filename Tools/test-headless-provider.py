#!/usr/bin/env python3
"""Run a signed, built RemoCon agent under launchd with the configuration app closed."""
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time
import uuid


def assert_absent(executable):
    query = subprocess.run(["/usr/bin/pgrep", "-x", executable], capture_output=True, text=True)
    if query.returncode == 0:
        raise SystemExit(f"Close {executable} first (PID {query.stdout.strip()}).")
    if query.returncode != 1 or query.stderr:
        raise SystemExit(f"Could not inspect {executable}: {query.stderr}")


def run(app):
    contents = app / "Contents"
    with (contents / "Library/LaunchAgents/xyz.arianet.RemoCon.agent.plist").open("rb") as stream:
        agent = app / plistlib.load(stream)["BundleProgram"]
    if not agent.is_file():
        raise SystemExit(f"Missing agent at {agent}")
    assert_absent("RemoCon-macOS")
    assert_absent("DummyRemote")
    domain = f"gui/{os.getuid()}"
    label = f"xyz.arianet.RemoCon.test.{uuid.uuid4()}"
    with tempfile.TemporaryDirectory(prefix="remocon-headless-") as directory:
        path = Path(directory)
        output = path / "output"
        job = path / "agent.plist"
        with job.open("wb") as stream:
            plistlib.dump(dict(Label=label, ProgramArguments=[str(agent), "--test-dummy-remote"],
                               RunAtLoad=True, StandardOutPath=str(output),
                               StandardErrorPath=str(path / "stderr")), stream)
        subprocess.run(["launchctl", "bootstrap", domain, job], check=True)
        try:
            for _ in range(150):
                status = subprocess.run(["launchctl", "print", f"{domain}/{label}"], check=True,
                                        capture_output=True, text=True).stdout
                if "last exit code =" in status and "state = not running" in status:
                    break
                time.sleep(0.2)
            else:
                raise SystemExit("Timed out waiting for the agent.")
            assert_absent("RemoCon-macOS")
            print(output.read_text().strip(), flush=True)
            if "last exit code = 0\n" not in status:
                print((path / "stderr").read_text().strip(), file=sys.stderr)
                raise SystemExit("launchd reported a failed probe.")
        finally:
            subprocess.run(["launchctl", "bootout", f"{domain}/{label}"], check=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python3 Tools/test-headless-provider.py PATH/RemoCon-macOS.app")
    run(Path(sys.argv[1]).resolve())
