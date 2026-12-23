#!/usr/bin/env python3
"""Blinded, slotted 325 MHz tuner-leakage experiment. Pluto stays at 325.315 MHz.

Only use on a cleared or shielded test path. The RTL tuner may radiate.
The receiver knows the slot boundaries, nominal PLL grid and random mask.
No transmitter readbacks, timestamps, key labels or other RF bands are saved.
"""
import argparse
from importlib import import_module
import json
from pathlib import Path
import secrets
import signal
import sys
import time

import numpy as np

if __name__ == "__main__":
    sys.dont_write_bytecode = True
probe = import_module("rtl-lo-check")
TARGET = 325_000_000
CENTER = TARGET + 315_000
# Avoid the local comb of interference every 100 Hz. Use the actual PLL grid.
OFFSETS = (-4060, -3840, -2960, -2740, -1750, -1530, -650, -430,
           450, 670, 1550, 1770, 2650, 2870, 3750, 3970)
TONES = np.array([probe.nominal_lo(TARGET + t) for t in OFFSETS])
BAND_RATE = 16384


def alphabet(mask):
    """Evaluate a degree-one polynomial over GF(16). Two words match at most
    once every 16 symbols. A fresh random translation whitens each slot."""
    if not 8 <= len(mask) <= 64:
        raise ValueError("Expected 8 to 64 slots")
    values = np.arange(256)[:, None]
    x = np.arange(len(mask)) % 16
    slope = values >> 4
    word = values & 15
    for bit in range(4):
        word = word ^ (slope * ((x >> bit) & 1))
        slope = (slope << 1) ^ ((slope >> 3) * 0x13)
    return word ^ (np.frombuffer(mask, np.uint8) & 15)


def narrow(raw, center, rate):
    samples = np.frombuffer(raw, "<i2")
    if not np.any(samples) or samples.min() <= -2048 or samples.max() >= 2047:
        raise ValueError("Missing or clipped I/Q")
    iq = samples.astype(np.float32).view(np.complex64)
    k = round((TARGET - center) * len(iq) / rate)
    half = len(iq) * BAND_RATE // (2 * probe.RATE)
    band = np.fft.fft(iq)[k - half:k + half]
    return np.fft.ifft(np.fft.ifftshift(band)).astype(np.complex64) * (len(band) / len(iq))


def capture(args):
    path = args.output
    path.mkdir(parents=True, exist_ok=False)
    mask = secrets.token_bytes(args.slots)
    keys = alphabet(mask)[args.byte]
    with probe.pluto(args.pluto, CENTER, 68) as (snap, center, rate):
        def record(name):
            data = []
            snap(None, args.blocks, keyed=True, sink=data.append)
            np.save(path / name, narrow(b"".join(data), center, rate))

        def select(index):
            state = tune(TARGET + OFFSETS[index] - probe.IF_HZ)
            if not args.closed_control and (
                not state["lock"] or state["dither"] or state["divider"] != 8
                or state["cached_pll_hz"] is None or abs(state["cached_pll_hz"] - TONES[index]) > .1
            ):
                raise RuntimeError("Unexpected RTL oscillator readback")

        record("pre")
        with probe.tuner(args) as (_, tune):
            select(0)
            time.sleep(5)
            start = time.monotonic()
            for i, key in enumerate(keys):
                select(int(key))
                record(f"slot{i}")
                if (i + 1) % 8 == 0:
                    print(f"Recorded {i + 1}/{len(keys)} slots", flush=True)
            elapsed = time.monotonic() - start
        record("post")
    meta = dict(center_hz=center, sample_rate_hz=rate, blocks=args.blocks, mask=mask.hex(), seconds=elapsed)
    (path / "receiver.json").write_text(json.dumps(meta, indent=2) + "\n")
    print(f"RTL closed. {elapsed:.3f} s per frame, {8/elapsed:.3f} payload bit/s")


# Measured on this radio pair using only the 325 MHz passband. The nearby
# line tracks the same drift as the keyed tones. Its physical origin is unknown.
REFERENCE_HZ = -8055.0
FFT_SIZE = 8 * BAND_RATE
BLOCK_CHOICES = (8, 16, 24, 32, 48, 64)


def measure(iq):
    """Remove in-band phase drift without looking at the mask or payload."""
    if (iq.ndim != 1 or iq.dtype.kind != "c" or not np.all(np.isfinite(iq))
            or not np.any(iq) or len(iq) > 2 * BAND_RATE):
        raise ValueError("Invalid I/Q")
    # The common center frequency and the sub-bin extraction error cancel
    # when referencing the tones to a line in the same slot.
    spec = np.fft.fft(iq, FFT_SIZE)
    power = abs(spec) ** 2
    bins = np.arange(-7440 * 8, -7380 * 8)
    peak = bins[power[bins].argmax()]
    noise = np.median(power)
    if not np.isfinite(noise) or noise <= 0:
        raise ValueError("No measurable noise floor")
    base = iq * np.exp(-2j * np.pi * peak * np.arange(len(iq)) / FFT_SIZE)
    # Track residual phase with a narrow Gaussian filter around the peak.
    freq = np.fft.fftfreq(len(iq), 1 / BAND_RATE)
    pilot = np.fft.ifft(np.fft.fft(base) * np.exp(-.5 * (freq / 1.2) ** 2))
    corrected = base * np.conj(pilot) / np.maximum(abs(pilot), 1e-12)
    powers = abs(np.fft.fft(corrected, FFT_SIZE)) ** 2
    indices = np.rint((TONES - TARGET - REFERENCE_HZ) * 8).astype(int)
    return powers[indices] * np.log(2) / np.median(powers), peak / 8, power[peak] / noise


def score(power, mask):
    words = alphabet(mask)
    if (power.shape != (len(mask) + 2, 16)
            or not np.isfinite(power).all() or np.any(power < 0)):
        raise ValueError("Invalid tone powers")
    live = power[1:-1]
    slots = np.arange(len(mask))
    # A fresh uniform mask makes each candidate's null score a sum of
    # independent uniform tone choices, conditional on the captured samples.
    points = np.rint(16 * np.minimum(np.sqrt(live), 3)).astype(int)
    totals = points[slots, words].sum(axis=1)
    values = np.argsort(-totals, kind="stable")
    winner = int(values[0])
    distribution = np.array([1.])
    for row in points:
        distribution = np.convolve(distribution, np.bincount(row) / 16)
    # Correct for searching all byte values. No offset search uses message scores.
    bound = min(1., 256 * distribution[totals[winner]:].sum())
    keys = words[winner]
    selected = live[slots, keys]
    closed = power[[0, -1]].mean(axis=0)[keys]
    ratio = 10 * np.log10((selected.mean() + 1e-12) / (closed.mean() + 1e-12))
    margin = int(totals[winner] - totals[values[1]])
    return dict(byte=winner, bound=float(bound), above_closed_db=float(ratio), margin=margin,
                supported=bool(bound <= .01 and ratio > 0 and margin > 0))


def analyze(path):
    meta = json.loads((path / "receiver.json").read_text())
    rate, center, blocks = meta["sample_rate_hz"], meta["center_hz"], meta["blocks"]
    if not (abs(rate - probe.RATE) <= 4 and abs(center - CENTER) <= 10 and blocks in BLOCK_CHOICES):
        raise ValueError("Unexpected Pluto settings")
    mask = bytes.fromhex(meta["mask"])
    alphabet(mask)
    names = ["pre", *(f"slot{i}" for i in range(len(mask))), "post"]
    samples = []
    for name in names:
        iq = np.load(path / (name + ".npy"), allow_pickle=False)
        if iq.shape != (blocks * BAND_RATE // 32,):
            raise ValueError(f"{name}: invalid capture length")
        samples.append(measure(iq))
    powers, peaks, strengths = map(np.array, zip(*samples))
    drift = peaks[1:-1] - REFERENCE_HZ
    # A noise maximum inside the pilot search region is insufficient.
    if np.median(strengths[1:-1]) < 20 or np.median(abs(np.diff(drift))) > 4:
        raise ValueError("No consistent in-band reference")
    result = score(powers, mask)
    result["drift_hz"] = [float(drift.min()), float(drift.max())]
    result["seconds"] = meta["seconds"]
    return result


def self_test():
    from unittest import TestCase
    test = TestCase()
    mask = bytes.fromhex("87456321abcde194531b32a9eb027ffa")
    words = alphabet(mask)
    test.assertEqual(np.min((words[1:] != words[0]).sum(axis=1)), 15)
    test.assertRaises(ValueError, alphabet, bytes(7))
    test.assertRaises(ValueError, narrow, bytes(16), CENTER, probe.RATE)
    test.assertRaises(ValueError, measure, np.zeros(100, complex))
    flat = np.ones((18, 16))
    test.assertFalse(score(flat, mask)["supported"])
    rng = np.random.default_rng(113)
    t = np.arange(BAND_RATE) / BAND_RATE
    for byte in (0, 139, 255):
        live = flat.copy()
        for i, key in enumerate(words[byte]):
            error = 623.5 + i * 1.25
            phase = np.exp(2j * np.pi * (error * t + .08 * np.sin(4 * t)))
            iq = phase * (np.exp(2j * np.pi * REFERENCE_HZ * t)
                          + .25 * np.exp(2j * np.pi * (TONES[key] - TARGET) * t))
            iq += rng.normal(size=len(t)) + 1j * rng.normal(size=len(t))
            power, peak, strength = measure(iq)
            test.assertGreater(strength, 20)
            test.assertAlmostEqual(peak, REFERENCE_HZ + error, delta=.5)
            live[i + 1] = power
        live[1:4] = 1
        result = score(live, mask)
        test.assertTrue(result["supported"])
        test.assertEqual(result["byte"], byte)
    print("PASS: 16-tone code, in-band drift, erasures, flat null and invalid input")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--self-test", action="store_true")
    group.add_argument("--analyze", type=Path)
    group.add_argument("--byte", type=lambda v: int(v, 0))
    group.add_argument("--closed-control", action="store_true", help="record with RTL closed")
    parser.add_argument("--slots", type=int, default=16, help="8..64 observations per byte")
    parser.add_argument("--blocks", type=int, default=48, choices=BLOCK_CHOICES, help="32 blocks per second")
    parser.add_argument("--serial")
    parser.add_argument("--pluto", default="usb:")
    parser.add_argument("--output", type=Path)
    parser.set_defaults(no_dither=True, drive="lna")
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif args.analyze:
        result = analyze(args.analyze)
        print(json.dumps(result, indent=2))
        print("SUPPORTED CANDIDATE" if result["supported"] else "UNVERIFIED",
              f"0x{result['byte']:02X} — compare to the withheld byte. No CRC.")
        return 0 if result["supported"] else 2
    else:
        if args.closed_control:
            args.byte = 0
        if not (args.output and 8 <= args.slots <= 64 and 0 <= args.byte <= 255
                and (args.closed_control or args.serial)):
            parser.error("Expected --output, 8..64 slots and either --byte 0..255 --serial or --closed-control")
        for signum in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(signum, signal.default_int_handler)
        capture(args)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, KeyError, TypeError, RuntimeError, EOFError) as error:
        sys.exit(f"UNVERIFIED: {error}")
