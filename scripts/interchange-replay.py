#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5", "sigmf==1.14.0", "soundfile==0.13.1"]
# ///
"""Exchange temporary I/Q pairs with the SigMF reference implementation and libsndfile."""

import argparse
import base64
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

import numpy as np
import sigmf
import soundfile as sf

FRAMES, RATE, CENTER = 131_075, 2_048_000, 100_000_000.25
FORMATS = {"ci8": "i1", "ci16_le": "<i2", "cf32_le": "<f4", "pcm16": "<i2", "float32": "<f4"}
WAV = {"pcm16": "PCM_16", "float32": "FLOAT"}


def samples(name):
    rng = np.random.default_rng(112)
    dtype = np.dtype(FORMATS[name])
    if dtype.kind == "f":
        return rng.uniform(-1, 1, size=(FRAMES, 2)).astype(dtype)
    bounds = np.iinfo(dtype)
    values = rng.integers(bounds.min, bounds.max + 1, size=(FRAMES, 2), dtype=dtype)
    values[0] = bounds.min, bounds.max
    return values


def write_reference(directory, name):
    directory.mkdir()
    values = samples(name)
    if name in WAV:
        path = directory / "input.wav"
        sf.write(path, values, RATE, subtype=WAV[name])
        reference, _ = sf.read(path, dtype="float32")
        recording = dict(id="00000000-0000-0000-0000-000000000001", sampleRate=RATE, centerFrequency=CENTER,
                         frameCount=FRAMES, durationSeconds=FRAMES / RATE, createdAt=0.125,
                         sha256=base64.b64encode(hashlib.sha256(values.tobytes()).digest()).decode())
        sidecar = dict(format="wav-iq", channelLayout="interleaved-iq", sampleFormat=name, recording=recording)
        path.with_suffix(".json").write_text(json.dumps(sidecar))
    else:
        path = directory / "input.sigmf-data"
        values.tofile(path)
        meta = sigmf.SigMFFile(data_file=path, global_info={"core:datatype": name, "core:sample_rate": RATE})
        meta.add_capture(0, {"core:frequency": CENTER, "core:datetime": "2001-01-01T00:00:00.125Z",
                             "core:global_index": 12345})
        meta.add_annotation(65535, 2, {"core:label": "boundary"})
        meta.tofile(path.with_suffix(""))
        reference = sigmf.fromfile(path).read_samples().view("<f4")
    reference.tofile(directory / "expected.f32")


def check_export(directory, name):
    expected = samples(name)
    if name in WAV:
        path, = directory.glob("ChromaSDR-*.wav")
        info = sf.info(path)
        assert (info.subtype, info.channels, info.frames, info.samplerate) == (WAV[name], 2, FRAMES, RATE)
        actual, _ = sf.read(path, dtype=expected.dtype.name)
        if name == "pcm16":
            # ChromaSDR's existing WAV-IQ writer uses the symmetric signed range.
            print(f"PCM16 · {np.count_nonzero(actual != expected)} of {actual.size} words changed at the negative endpoint")
            expected = np.maximum(expected, -32767)
        np.testing.assert_array_equal(actual, expected)
        data = json.loads(path.with_suffix(".json").read_text())["recording"]
        assert data["centerFrequency"] == CENTER
        assert base64.b64decode(data["sha256"]) == hashlib.sha256(actual.tobytes()).digest()
    else:
        path, = directory.glob("ChromaSDR-*.sigmf-meta")
        meta = sigmf.fromfile(path)
        meta.validate()
        capture, = meta.get_captures()
        assert meta.get_global_field("core:datatype") == name and meta.sample_rate == RATE
        assert capture["core:frequency"] == CENTER and capture["core:sample_start"] == 0
        assert capture["core:global_index"] == 12345
        assert datetime.fromisoformat(capture["core:datetime"]).tzinfo == timezone.utc
        payload = path.with_suffix(".sigmf-data").read_bytes()
        assert hashlib.sha512(payload).hexdigest() == meta.get_global_field("core:sha512")
        assert payload == expected.tobytes()
        np.testing.assert_array_equal(meta.read_samples(), sigmf.fromfile(directory / "input.sigmf-meta").read_samples())
    print(f"PASS {name} export · {FRAMES} frames")


def main():
    if not __debug__:
        raise RuntimeError("Run with Python assertions enabled.")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runner", type=Path, help="existing ChromaSDRTests executable")
    args = parser.parse_args()
    command = [args.runner.resolve()] if args.runner else ["swift", "run", "-c", "release", "ChromaSDRTests"]
    print(f"sigmf {sigmf.__version__}, soundfile {sf.__version__}, libsndfile {sf.__libsndfile_version__}", flush=True)
    with tempfile.TemporaryDirectory(prefix="ChromaSDR-interchange-") as tmp:
        for name in FORMATS:
            write_reference(Path(tmp) / name, name)
        env = dict(os.environ, CHROMASDR_TEST_FILTER="interchange external", CHROMASDR_INTERCHANGE_DIRECTORY=tmp)
        subprocess.run(command, env=env, cwd=Path(__file__).resolve().parents[1], check=True)
        for name in FORMATS:
            check_export(Path(tmp) / name, name)


if __name__ == "__main__":
    main()
