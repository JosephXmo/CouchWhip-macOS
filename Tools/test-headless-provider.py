#!/usr/bin/env python3
"""Run a signed, built RemoCon agent under launchd with the configuration app closed."""
import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import shutil
import struct
import sys
import tempfile
import time
import uuid
import wave


def assert_absent(executable):
    query = subprocess.run(["/usr/bin/pgrep", "-x", executable], capture_output=True, text=True)
    if query.returncode == 0:
        raise SystemExit(f"Close {executable} first (PID {query.stdout.strip()}).")
    if query.returncode != 1 or query.stderr:
        raise SystemExit(f"Could not inspect {executable}: {query.stderr}")


def check_wave(path):
    with wave.open(str(path), "rb") as audio:
        expected = (1, 2, 16000, 1600)
        actual = (audio.getnchannels(), audio.getsampwidth(), audio.getframerate(), audio.getnframes())
        if actual != expected:
            raise SystemExit(f"Unexpected WAV format or length: {actual}")
        samples = audio.readframes(1600)
    expected_pcm = struct.pack("<40h", *([4096] * 20 + [-4096] * 20)) * 40
    if samples != expected_pcm:
        raise SystemExit("WAV payload did not reproduce the dummy waveform.")


def run(app, wave_path, virtual_hid):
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
        arguments = [str(agent), "--test-dummy-remote"]
        if virtual_hid:
            arguments.append("--virtual-hid")
        if wave_path is not None:
            arguments.append("--wav")
        with job.open("wb") as stream:
            plistlib.dump(dict(Label=label, ProgramArguments=arguments,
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
            diagnostic = (path / "stderr").read_text().strip()
            if "last exit code = 0\n" not in status:
                print(diagnostic, file=sys.stderr)
                raise SystemExit("launchd reported a failed probe.")
            if wave_path is None:
                print(output.read_text().strip())
            else:
                check_wave(output)
                # Publish only a complete, verified recording, on the destination filesystem.
                with tempfile.NamedTemporaryFile(dir=wave_path.parent, delete=False) as pending:
                    staged = Path(pending.name)
                try:
                    shutil.copyfile(output, staged)
                    os.replace(staged, wave_path)
                finally:
                    staged.unlink(missing_ok=True)
                print(diagnostic)
                print(f"Verified 1600 PCM samples in {wave_path}")
        finally:
            subprocess.run(["launchctl", "bootout", f"{domain}/{label}"], check=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path, help="Path to the built RemoCon-macOS.app")
    parser.add_argument("--wav", type=Path, metavar="FILE", help="Verify and save the decoded fixture as WAV")
    parser.add_argument("--virtual-hid", action="store_true", help="Create a system virtual keyboard and send F13 down and up")
    args = parser.parse_args()
    run(args.app.resolve(), args.wav, args.virtual_hid)
