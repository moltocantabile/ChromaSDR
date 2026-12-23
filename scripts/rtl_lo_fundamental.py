#!/usr/bin/env python3
"""One-byte R820T experiment with independent 325 MHz reception on Pluto.

Capture uses ~924 MiB and ~3 minutes. Only the two usual oscillator positions
are keyed. Independent 4× observations carry no payload and estimate clock
drift. Give the directory to the decoder without revealing the byte. Compare
the top prediction with the original only after decoding. Requires NumPy and,
for capture, the same libraries as rtl-lo-check.py.
"""
import argparse
from importlib import import_module
import json
from pathlib import Path
import secrets
import shutil
import signal
import sys
import time

import numpy as np

if __name__ == "__main__":
    sys.dont_write_bytecode = True
from rtl_lo_tracking import probability

probe = import_module("rtl-lo-check")
TARGET = 325_000_000
OFFSETS = (-2900, 3700)
TONES = np.array([probe.nominal_lo(TARGET + shift) for shift in OFFSETS])
DIRECT_OFFSETS = (210_000, 315_000)
ANCHOR_OFFSET = 250_000
DIRECT_BLOCKS, ANCHOR_BLOCKS = 48, 12


def codebook(mask):
    # Linear [32,8,12] code. The last two quadratic rows extend the affine
    # functions on five bits. Each independent mask bit flips a whole pair.
    x = np.unpackbits(np.arange(32, dtype=np.uint8)[:, None], axis=1)[:, 3:].T
    a, b, c, d, _ = x
    generator = np.vstack((np.ones_like(a), x, (a & c) ^ (b & d), (a & d) ^ (b & c) ^ (b & d)))
    bits = np.unpackbits(np.arange(256, dtype=np.uint8)[:, None], axis=1)
    if len(mask) != 4:
        raise ValueError("Expected a four-byte whitening mask")
    return (bits @ generator) % 2 ^ np.unpackbits(np.frombuffer(mask, dtype=np.uint8))


def db(p):
    return 10 * np.log10(np.maximum(p, 1e-20))


def spectrum(path, snapshots, name, center, blocks):
    record = snapshots[name]
    rate, actual = record["sample_rate_hz"], record["center_hz"]
    if abs(rate - probe.RATE) > 4 or abs(actual - center) > 10 or record["blocks"] != blocks:
        raise ValueError(f"{name}: unexpected Pluto readback")
    count = blocks * probe.BLOCK
    raw = np.fromfile(path / f"{name}.ci16", "<i2", count=2 * count + 1)
    if len(raw) != 2 * count or raw.max() >= 2047 or raw.min() <= -2048 or not np.any(raw):
        raise ValueError(f"{name}: invalid length, clipped or missing samples")
    iq = raw.astype(np.float32).view(np.complex64) / 2048
    window = np.hanning(count).astype(np.float32)
    power = abs(np.fft.fft(iq * window)) ** 2 / (np.sum(window * window) * rate)
    return power, actual, rate / count


def estimate_error(spec, target):
    # Fit the Hann main lobe in linear amplitude. The anchor frequency
    # alternates on a fixed schedule, independent of the payload.
    power, center, spacing = spec
    mid = round((4 * target + 2500 - center) / spacing)
    radius = round(1500 / spacing)
    bins = mid + np.arange(-radius, radius + 1)
    k = bins[np.argmax(power[bins])]
    snr = db(power[k] * np.log(2) / max(np.median(power[bins]), 1e-20))
    if snr < 16:
        raise ValueError("Insufficient signal at the 4× reference")
    left, peak, right = np.sqrt(power[k - 1:k + 2]).astype(float)
    delta = 2 * (right - left) / (2 * peak + left + right)
    return (center + (k + delta) * spacing) / 4 - target


def direct(spec, error):
    # Integrate a fixed ±2 Hz around each position, including fractional
    # bin widths. No adjustment based on the 325 MHz measurements.
    power, center, spacing = spec
    k = (TONES - center + error) / spacing
    radius = 2 / spacing
    bins = np.rint(k[:, None]).astype(int) + np.arange(-int(radius) - 2, int(radius) + 3)
    weights = np.clip(radius + .5 - abs(bins - k[:, None]), 0, 1)
    return np.sum(power[bins] * weights, axis=1) * spacing


def measurements(path, snapshots):
    live, closed = [], []
    for trial in range(4):
        center = TARGET + DIRECT_OFFSETS[trial % 2]

        def rx(name):
            return spectrum(path, snapshots, name, center, DIRECT_BLOCKS)

        pre, post = rx(f"pre{trial}"), rx(f"post{trial}")
        anchors = [estimate_error(spectrum(path, snapshots, f"h{trial}-{i}",
                                           4 * TARGET + ANCHOR_OFFSET, ANCHOR_BLOCKS),
                                  TONES[(trial + i) % 2]) for i in range(5)]
        print(f"Trial {trial + 1} estimated error at 325 MHz (Hz)", np.round(anchors, 2), flush=True)
        for step in range(16):
            i, j = divmod(step, 4)
            # Four evenly spaced observations between reference measurements.
            error = anchors[i] + (anchors[i + 1] - anchors[i]) * (j + 1) / 5
            live.append(direct(rx(f"on{trial}-{step}"), error))
            closed.append((direct(pre, error) + direct(post, error)) / 2)
    return np.array(live).reshape(32, 2, 2), np.array(closed).reshape(32, 2, 2)


def rank(mask, live, closed):
    diff = (db(live[:, 0]) - db(live[:, 1])) * [1, -1]
    orders = codebook(mask)
    signs = 1.0 - 2.0 * orders
    scores = signs @ diff.mean(axis=1) / 32
    top = np.argsort(-scores, kind="stable")[:3]
    value = top[0]
    signed = diff * signs[value, :, None]
    gain = signed.mean(axis=1)
    match = orders[value, :, None] == np.arange(2)
    excess = np.take_along_axis(db(live) - db(closed), (~match)[:, None, :].astype(int), axis=1)[:, 0]
    # Under the null each independent whitening bit randomizes the pair sign.
    # The decoded byte was selected from 256 candidates, so bound the
    # familywise false-alarm probability even when candidates are correlated.
    bound = min(1., 256 * probability(gain))
    by_center = gain.reshape(2, 2, 8).mean(axis=(0, 2))
    return dict(top=top, scores=scores[top], right=np.sum(gain > 0), paired=signed.mean(axis=0),
                closed=excess.mean(axis=0), centers=by_center, bound=bound)


def decode(path):
    meta = json.loads((path / "anchors.json").read_text())
    if meta["frequency_hz"] != TARGET or meta["blind"] is not True:
        raise ValueError("Expected a blinded 325 MHz recording")
    result = rank(bytes.fromhex(meta["mask"]), *measurements(path, meta["snapshots"]))
    print("Byte candidates by mean pair contrast in dB:",
          ", ".join(f"0x{b:02X} ({s:+.3f})" for b, s in zip(result["top"], result["scores"])))
    print(f"Best candidate: {result['right']}/32 pairs, corrected p ≤ {result['bound']:.6g}")
    print("Per tone dB vs alternate", np.round(result["paired"], 3),
          "vs closed", np.round(result["closed"], 3))
    print("Pair contrast in dB at +210 and +315 kHz RX offsets", np.round(result["centers"], 3))
    supported = (result["bound"] <= .01 and result["right"] >= 24
                 and all(np.min(result[k]) > 0 for k in ("centers", "paired", "closed")))
    print("SUPPORTED CANDIDATE" if supported else "UNVERIFIED",
          "— compare prediction to the withheld byte. No CRC in this experiment.")
    return supported


def capture(args):
    path = args.output
    path.mkdir(parents=True, exist_ok=False)
    required = (72 * DIRECT_BLOCKS + 20 * ANCHOR_BLOCKS) * probe.BLOCK * 4
    if shutil.disk_usage(path).free < required:
        raise OSError(f"Need {required / 2**20:.0f} MiB for Pluto recordings")
    mask = secrets.token_bytes(4)
    swaps = codebook(mask)[args.byte].reshape(4, 8)
    snapshots = {}

    def save(rx, name, blocks=DIRECT_BLOCKS):
        snap, center, rate = rx
        snap(path / f"{name}.ci16", blocks, keyed=True)
        snapshots[name] = dict(center_hz=center, sample_rate_hz=rate, blocks=blocks)

    def key(index):
        state = tune(TARGET + OFFSETS[index] - probe.IF_HZ)
        if (not state["lock"] or state["cached_pll_hz"] is None or state["dither"]
                or state["divider"] != 8 or abs(state["cached_pll_hz"] - TONES[index]) > .1):
            raise RuntimeError("Unexpected RTL oscillator readback")
        time.sleep(.075)

    for trial, order in enumerate(swaps):
        center = TARGET + DIRECT_OFFSETS[trial % 2]
        print(f"Trial {trial + 1}/4, RTL closed", flush=True)
        with probe.pluto(args.pluto, center, 68) as rx:
            save(rx, f"pre{trial}")
        with probe.tuner(args) as (_, tune):
            for i in range(5):
                key((trial + i) % 2)
                with probe.pluto(args.pluto, 4 * TARGET + ANCHOR_OFFSET, 56) as rx:
                    save(rx, f"h{trial}-{i}", ANCHOR_BLOCKS)
                if i < 4:
                    with probe.pluto(args.pluto, center, 68) as rx:
                        for step in range(4 * i, 4 * i + 4):
                            key(int(order[step // 2]) ^ (step % 2))
                            save(rx, f"on{trial}-{step}")
        print("RTL closed, post", flush=True)
        with probe.pluto(args.pluto, center, 68) as rx:
            save(rx, f"post{trial}")
    # No sender readbacks, message, pair labels or command timestamps.
    meta = dict(frequency_hz=TARGET, blind=True, mask=mask.hex(), snapshots=snapshots)
    (path / "anchors.json").write_text(json.dumps(meta, indent=2) + "\n")


def self_test():
    from unittest import TestCase
    test = TestCase()
    mask = bytes.fromhex("f507193b")
    codes = codebook(mask)
    test.assertEqual(np.min(np.sum(codes[1:] != codes[0], axis=1)), 12)
    closed = np.ones((32, 2, 2))
    for value in (0, 1, 83, 255):
        order = codes[value, :, None]
        correct = order == np.arange(2)
        live = 1. + np.stack((correct, ~correct), axis=1) * 5
        live[:3] = live[:3, ::-1]
        result = rank(mask, live, closed)
        test.assertEqual(result["top"][0], value)
        test.assertEqual(result["right"], 29)
        test.assertLess(result["bound"], .01)
        test.assertTrue(np.min(result["closed"]) > 0)
    test.assertEqual(rank(mask, closed, closed)["bound"], 1)
    test.assertRaises(ValueError, codebook, bytes(3))
    # The same sub-bin error must transfer from 4× to the direct bins.
    spacing = 2.
    center = 4 * TARGET + 8000
    k = np.arange(65_536)
    error = 648.31
    freq = 4 * (TONES[1] + error) - center
    tone = np.exp(2j * np.pi * k * freq / (len(k) * spacing))
    power = abs(np.fft.fft(tone * np.hanning(len(k)))) ** 2
    readback = estimate_error((power, center, spacing), TONES[1])
    test.assertAlmostEqual(readback, error, places=4)
    test.assertRaises(ValueError, estimate_error, (np.ones_like(power), center, spacing), TONES[1])
    for offset in (7000, 11000):
        p = np.ones_like(power)
        p[round((TONES[0] + error - TARGET - offset) / spacing)] = 100
        low, high = direct((p, TARGET + offset, spacing), readback)
        test.assertGreater(low, 20 * high)
    print("PASS: clock transfer, code distance, soft correction, null and malformed mask")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--analyze", type=Path, help="decode a blinded directory offline")
    group.add_argument("--self-test", action="store_true")
    group.add_argument("--byte", type=lambda v: int(v, 0), help="capture one test byte (0..255)")
    parser.add_argument("--output", type=Path)
    parser.add_argument("--serial", help="R820T/2 serial number")
    parser.add_argument("--pluto", default="usb:")
    parser.set_defaults(no_dither=True, drive="mix", closed_control=False)
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif args.analyze:
        return 0 if decode(args.analyze) else 2
    else:
        if not (0 <= args.byte <= 255 and args.serial and args.output):
            parser.error("Capture requires --byte 0..255, --serial and --output")
        for signum in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(signum, signal.default_int_handler)
        capture(args)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        sys.exit(130)
    except (OSError, ValueError, KeyError, TypeError, RuntimeError) as error:
        sys.exit(f"UNVERIFIED: {error}")
