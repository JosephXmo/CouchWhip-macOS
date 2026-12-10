"""Test the installed dual HAL with two synthetic remote sessions and two recording clients."""
import argparse
from array import array
from contextlib import ExitStack
import json
import math
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import wave


RATE = 16000
AMPLITUDE = 6000
NAMES = ("CW - Mixed Voice", "CW - Selected Voice")
# Each phase lasts 1.5 seconds. Flags give the expected presence of A (400 Hz) and B (1000 Hz).
PHASES = [
    ("A selected", (1, 1), (1, 0)),
    ("B selected", (1, 1), (0, 1)),
    ("no selection", (1, 1), (0, 0)),
    ("A selected again", (1, 1), (1, 0)),
    ("A disconnected", (0, 1), (0, 0)),
    ("B after A disconnected", (0, 1), (0, 1)),
]


def stop_reader(proc):
    if proc.poll() is None:
        try:
            proc.communicate(input=b"q\n", timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.communicate()


def record(products, directory):
    repo = Path(__file__).resolve().parents[1]
    fixture = directory / "route-fixture"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-module-cache-path", str(directory / "modules"),
        "-F", str(products), "-Xlinker", "-rpath", "-Xlinker", str(products),
        repo / "Service/ServiceAgent/MicrophoneOutput.swift", repo / "Service/ServiceAgent/VoiceRouting.swift",
        repo / "Tools/route-audio-fixture.swift", "-o", fixture,
    ], check=True)
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        raise RuntimeError("Install ffmpeg with the AVFoundation input device to run the system test.")
    with ExitStack() as stack:
        readers = []
        for name in NAMES:
            log = stack.enter_context((directory / (name + ".log")).open("wb"))
            destination = directory / (name + ".wav")
            proc = subprocess.Popen([
                ffmpeg, "-hide_banner", "-nostats", "-loglevel", "error", "-n", "-f", "avfoundation",
                "-i", ":" + name, "-ac", "1", "-ar", str(RATE), "-c:a", "pcm_s16le", destination,
            ], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=log)
            stack.callback(stop_reader, proc)
            readers.append((proc, destination))
        deadline = time.monotonic() + 15
        while not all(path.exists() for _, path in readers):
            if any(proc.poll() is not None for proc, _ in readers) or time.monotonic() >= deadline:
                raise RuntimeError("Could not open both CW input devices. Check the installed HAL, mic access, and reader logs.")
            time.sleep(0.05)
        result = subprocess.run([fixture], text=True, stdout=subprocess.PIPE, check=True, timeout=30)
        time.sleep(0.4)
    for proc, destination in readers:
        if proc.returncode:
            raise RuntimeError(f"Reader for {destination.name} exited with {proc.returncode}")
    return json.loads(result.stdout)


def magnitude(samples, frequency):
    """Peak amplitude of an exact integer number of cycles, independent of its phase."""
    omega = 2 * math.pi * frequency / RATE
    cosine_sum = sum(value * math.cos(omega * i) for i, value in enumerate(samples))
    sine_sum = sum(value * math.sin(omega * i) for i, value in enumerate(samples))
    return 2 * math.hypot(cosine_sum, sine_sum) / len(samples)


def verify(path, name, gain, bus):
    with wave.open(str(path), "rb") as stream:
        if (stream.getnchannels(), stream.getframerate(), stream.getsampwidth()) != (1, RATE, 2):
            raise ValueError(f"Unexpected WAV format for {name}")
        samples = array("h", stream.readframes(stream.getnframes()))
    peak = AMPLITUDE * gain
    start = next((i for i, value in enumerate(samples) if abs(value) > peak * 0.3), None)
    if start is None:
        raise ValueError(f"{name} was silent")
    for index, phase in enumerate(PHASES):
        title, expected = phase[0], phase[bus + 1]
        # The graphs start independently. Inspect three disjoint stable windows per phase,
        # away from the loopback latency and Core Audio's volume transitions.
        levels = []
        for offset in (0.40, 0.65, 0.90):
            frame = start + round((index * 1.5 + offset) * RATE)
            block = samples[frame:frame + RATE // 10]
            if len(block) != RATE // 10:
                raise ValueError(f"Truncated recording at {name}, {title}")
            tones = [magnitude(block, hz) / peak for hz in (400, 1000)]
            for hz, measured, present in zip((400, 1000), tones, expected):
                if (present and not 0.9 <= measured <= 1.1) or (not present and measured > 0.015):
                    raise ValueError(f"{name}, {title}, {offset}s, {hz} Hz: expected {present}, measured {measured:.4f}")
            if not any(expected) and max(map(abs, block)) > max(2.0, peak * 0.015):
                raise ValueError(f"Unexpected audio in a silent phase of {name}")
            levels.append(tones)
        print(f"{name} / {title}: 400 Hz {levels[1][0]:.3f}, 1000 Hz {levels[1][1]:.3f}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("products", type=Path, help="Build products directory containing Core.framework")
    parser.add_argument("--recordings", type=Path, help="Keep WAVs and logs in this new directory")
    args = parser.parse_args()
    with ExitStack() as stack:
        if args.recordings:
            directory = args.recordings.resolve()
            directory.mkdir()
        else:
            directory = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="cw-system-audio-")))
        gains = record(args.products.resolve(), directory)
        for bus, (name, gain) in enumerate(zip(NAMES, gains)):
            verify(directory / (name + ".wav"), name, gain, bus)


if __name__ == "__main__":
    main()
