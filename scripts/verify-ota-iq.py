#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5"]
# ///
"""Look for a short CW burst in a saved native ChromaSDR RTL-SDR .iq recording.

Leave at least four seconds of quiet recording on either side of the burst.
Use an independent UTC trigger time to check temporal alignment. Without it the
report identifies spectral candidates only. Use --preflight on a separate quiet
recording to check for stale samples and interference before a test. No device
access or transmission.
"""

import argparse
import base64
from datetime import datetime, timezone
import hashlib
import json
import math
from pathlib import Path

import numpy as np


def db(power):
    return 10 * np.log10(np.maximum(power, 1e-26))


def utc(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).isoformat(timespec="milliseconds")


def spectra(samples, rate, center, target):
    """Retain only the ±20 kHz region from nonoverlapping ~16 ms Hann spectra."""
    size = 1 << round(math.log2(0.016 * rate))
    step = rate / size
    first = math.ceil((target - center - 20_000) / step)
    last = math.floor((target - center + 20_000) / step)
    if first <= -size // 2 or last >= size // 2 - 1:
        raise ValueError("Target and ±20 kHz guard must fit inside the recorded passband")
    bins = np.arange(first - 1, last + 2)
    window = np.hanning(size).astype(np.float32)
    window /= window.sum()
    rows = len(samples) // size
    power = np.empty((rows, len(bins) - 2), dtype=np.float32)
    for start in range(0, rows, 32):
        block = samples[start * size : min(rows, start + 32) * size].reshape(-1, size)
        spectrum = np.fft.fft(block * window, axis=1)
        tone = abs(spectrum[:, bins]) ** 2
        # Three bins cover the Hann main lobe including a small frequency drift.
        power[start : start + 32] = tone[:, :-2] + tone[:, 1:-1] + tone[:, 2:]
    if not np.isfinite(power).all():
        raise ValueError("Invalid I/Q samples")
    return power, center + bins[1:-1] * step, size / rate


def repeated_fifo(samples):
    # A stalled RTL2832U can return a repeating 3,760-byte FIFO with perfect
    # sample counters. Compare four complete periods, even in low-bit-depth RF.
    period = 1_880
    block = period * 4
    rows = samples[: len(samples) // block * block].reshape(-1, block)
    return sum(np.array_equal(row[:-period], row[period:]) for row in rows), len(rows)


def coherent_tone(samples, rate, center, target, trigger_seconds):
    """Look for stable weak CW with 7.25 Hz bins and an independent trigger."""
    size = round(rate * 0.138)
    step = rate / size
    bins = np.arange(math.ceil((target - center - 20_000) / step),
                     math.floor((target - center + 20_000) / step) + 1)
    hz = center + bins * step
    signal = abs(hz - target) <= 5_000
    window = np.hanning(size).astype(np.float32)
    window /= window.sum()

    def periodogram(start):
        return abs(np.fft.fft(samples[start:start + size] * window)[bins]) ** 2

    # Average each bin outside the event to suppress standing spurs.
    quiet = np.arange(round(0.25 * rate), round(3.25 * rate) - size, size)
    pre = np.stack([periodogram(i)[signal] for i in quiet])
    post = np.stack([periodogram(len(samples) - i - size)[signal] for i in quiet])
    baseline = np.maximum(pre.mean(axis=0), post.mean(axis=0))
    # Under complex white Gaussian noise, the power ratio to the mean of N
    # independent quiet spectra has tail (1 + ratio / N)^(-N). A union bound
    # covers searching ALL bins and time shifts, even when they overlap. The
    # max of two quiet means and a guard is at least the mean used in the bound.
    shifts = range(-150, 301, 15)
    n = len(pre) + len(post)
    threshold = db(n * math.expm1(math.log(len(shifts) * signal.sum() / 1e-6) / n))
    best = None
    for ms in shifts:
        start = round((trigger_seconds + ms / 1_000) * rate)
        if start < 3.25 * rate or start + size > len(samples) - 3.25 * rate:
            continue
        power = periodogram(start)
        # Mean of exponential noise power estimated from its median.
        guard = np.median(power[~signal]) / math.log(2)
        floor = np.maximum(baseline, guard)
        excess = db(power[signal]) - db(floor)
        index = int(np.argmax(excess))
        if best is None or excess[index] > best["excess_db"]:
            offset, bin_index, noise = start, bins[signal][index], floor[index]
            best = dict(window_seconds=size / rate, bin_hz=step,
                        relative_seconds=start / rate - trigger_seconds,
                        strongest_hz=hz[signal][index], frequency_error_hz=hz[signal][index] - target,
                        excess_db=excess[index], threshold_db=threshold, candidate=False)
    if best is None:
        return None
    # Compare the selected maximum with the maxima in the adjoining quiet data.
    # Leave the measured bin out of its own reference average.
    reference = np.concatenate((pre, post))
    other = (reference.sum(axis=0) - reference) / (n - 1)
    best["quiet_max_db"] = (db(reference) - db(other)).max()
    if best["excess_db"] < max(threshold, best["quiet_max_db"]):
        return best

    # A short impulse can also fill a single spectrum. Check coherent energy in
    # two disjoint 30 ms intervals, then reject other bursts at the same RF.
    oscillator = np.exp(-2j * np.pi * bin_index * np.arange(size) / size).astype(np.complex64)
    mixed = samples[offset:offset + size] * oscillator
    middle, gap, length = size // 2, round(rate * 0.01), round(rate * 0.03)
    early = mixed[middle - gap - length:middle - gap].mean()
    late = mixed[middle + gap:middle + gap + length].mean()
    sub_noise = noise / (np.dot(window, window) * length)
    best["weakest_half_db"] = db(min(abs(early)**2, abs(late)**2)) - db(sub_noise)
    weights = window * oscillator
    background = (
        abs(np.dot(samples[i:i + size], weights))**2
        for i in range(round(rate * 0.25), len(samples) - round(rate * 0.25) - size, size // 2)
        if abs(i - offset) > 0.3 * rate
    )
    best["other_burst_max_db"] = db(max(background)) - db(noise)
    best["candidate"] = bool(best["weakest_half_db"] >= 4 and (early * late.conjugate()).real > 0
                             and best["other_burst_max_db"] < 10)
    return best


def preflight(samples, rate, center, target):
    """Compare 1 s bins in the quiet capture using the same guard limits as verify."""
    repeated, total = repeated_fifo(samples)
    power, hz, dt = spectra(samples, rate, center, target)
    second = round(1 / dt)
    # Discard startup and any partial second at the tail.
    power = power[round(0.25 / dt):]
    count = len(power) // second
    if count < 3:
        raise ValueError("Need at least three complete baseline windows")
    means = power[: count * second].reshape(count, second, -1).mean(axis=1)
    signal = abs(hz - target) <= 5_000
    floor = np.median(means[:, signal])
    spread = np.ptp(db(means[:, signal].max(axis=1)))
    target_excess = db(means[:, signal].max()) - db(floor)
    guard_excess = db(means[:, ~signal].max()) - db(floor)
    checks = {
        "no_repeating_fifo": repeated == 0,
        "nonzero_baseline": floor > 1e-20,
        "target_spread_at_most_3_db": spread <= 3,
        "target_at_most_3_db": target_excess <= 3,
        "guard_at_most_6_db": guard_excess <= 6,
    }
    head = samples[: int(rate)]
    return {
        "baseline_ok": all(checks.values()), "checks": checks,
        "repeating_fifo_blocks": repeated, "tested_fifo_blocks": total,
        "first_second_i_levels": len(np.unique(head.real)),
        "first_second_q_levels": len(np.unique(head.imag)),
        "windows": count, "window_seconds": second * dt, "bin_hz": 1 / dt,
        "target_spread_db": spread, "target_excess_db": target_excess,
        "guard_excess_db": guard_excess,
        "strongest_guard_hz": hz[~signal][np.argmax(means[:, ~signal].max(axis=0))],
    }


def analyze(samples, rate, center, target, trigger_seconds=None):
    repeated, total = repeated_fifo(samples)
    power, hz, dt = spectra(samples, rate, center, target)
    signal = abs(hz - target) <= 5_000
    second = round(1 / dt)
    margin = round(0.25 / dt)
    left = margin + 3 * second
    right = len(power) - left
    pre = power[margin:left].reshape(3, second, -1).mean(axis=1)
    post = power[right : right + 3 * second].reshape(3, second, -1).mean(axis=1)
    baseline = np.median(pre[:, signal])
    during = power[left:right, signal]
    guard = np.median(power[left:right, ~signal], axis=1)
    # A stationary spur, broadband level change or isolated spike must not pass.
    floor = np.maximum(pre[:, signal].mean(axis=0), baseline)
    excess = db(during) - db(np.maximum(floor, guard[:, None]))
    streak = np.lib.stride_tricks.sliding_window_view(excess, 4, axis=0).min(axis=-1)
    row, column = np.unravel_index(streak.argmax(), streak.shape)
    times = np.flatnonzero(streak.max(axis=1) >= 10)
    start = int(times[0]) if len(times) else int(row)
    span = (times[-1] + 4 - start) * dt if len(times) else 0
    spread = np.ptp(db(pre[:, signal].max(axis=1)))
    post_target = db(post[:, signal].max()) - db(baseline)
    post_guard = db(post[:, ~signal].max()) - db(baseline)
    checks = {
        "no_repeating_fifo": repeated == 0,
        "nonzero_baseline": baseline > 1e-20,
        "pre_spread_at_most_3_db": spread <= 3,
        "four_windows_at_least_10_db": len(times) > 0,
        "single_burst_within_300_ms": 0 < span <= 0.3,
        "post_target_at_most_3_db": post_target <= 3,
        "post_guard_at_most_6_db": post_guard <= 6,
    }
    peak = during[row : row + 4, column].mean()
    result = {
        "repeating_fifo_blocks": repeated,
        "tested_fifo_blocks": total,
        "window_seconds": dt,
        "bin_hz": 1 / dt,
        "strongest_candidate_hz": hz[signal][column],
        "frequency_error_hz": hz[signal][column] - target,
        "candidate_start_seconds": (left + start) * dt,
        "above_threshold_span_seconds": span,
        "minimum_excess_db": streak[row, column],
        "mean_excess_over_baseline_db": db(peak) - db(baseline),
        "mean_excess_over_guard_db": db(peak) - db(guard[row : row + 4].mean()),
        "pre_target_spread_db": spread,
        "post_target_excess_db": post_target,
        "post_guard_excess_db": post_guard,
        "checks": checks,
        "spectral_candidate": all(checks.values()),
    }
    # Report the trigger vicinity separately even when the strongest noise peak
    # in the full capture falls well outside it.
    if trigger_seconds is not None:
        times = (left + np.arange(len(streak))) * dt - trigger_seconds
        timed = np.flatnonzero((times >= -1) & (times + 4 * dt <= 1))
        if len(timed):
            i, j = np.unravel_index(streak[timed].argmax(), streak[timed].shape)
            result["trigger_window"] = {
                "strongest_hz": hz[signal][j],
                "relative_seconds": times[timed[i]],
                "minimum_excess_db": streak[timed[i], j],
            }
    return result


def trigger_check(samples, rate, center, target, trigger_seconds, result):
    tone = coherent_tone(samples, rate, center, target, trigger_seconds)
    checks = result["checks"]
    clean = (checks["no_repeating_fifo"] and checks["nonzero_baseline"]
             and checks["pre_spread_at_most_3_db"] and checks["post_target_at_most_3_db"]
             and checks["post_guard_at_most_6_db"] and result["above_threshold_span_seconds"] <= 0.3)
    result["coherent_diagnostic"] = tone
    result["coherent_candidate"] = bool(clean and tone and tone["candidate"])


def verify(path, target, trigger, *, quiet=False):
    metadata = json.loads(path.with_suffix(".json").read_text())
    size = path.stat().st_size
    rate = float(metadata["sampleRate"])
    center = float(metadata["centerFrequency"])
    if not str(metadata.get("deviceID", "")).startswith("rtlsdr:"):
        raise ValueError("External evidence requires a native RTL-SDR receiver ID")
    if not 200_000 <= rate <= 3_200_000 or not math.isfinite(center + target):
        raise ValueError("Expected a finite target and a 200 kS/s–3.2 MS/s RTL recording")
    minimum = 3.25 if quiet else 8
    if size != metadata["frameCount"] * 8 or not minimum <= size / (8 * rate) <= 300:
        raise ValueError(f"Expected {minimum}–300 seconds of interleaved Float32 I/Q matching the sidecar")
    if (metadata.get("droppedSamples") != 0 or metadata.get("discontinuities") != 0
            or metadata.get("gapOffsets")):
        raise ValueError("Sample continuity missing or interrupted")
    with path.open("rb") as file:
        digest = hashlib.file_digest(file, "sha256").digest()
    if digest != base64.b64decode(metadata["sha256"], validate=True):
        raise ValueError("Recording SHA-256 mismatch")
    start = float(metadata["createdAt"]) + 978_307_200  # Swift Date reference epoch.
    samples = np.memmap(path, dtype="<c8", mode="r")
    result = dict(
        sha256=digest.hex(),
        device=metadata.get("deviceID"),
        sample_rate_hz=rate,
        center_hz=center,
        target_hz=target,
        frame_count=metadata["frameCount"],
        recording_start_utc=utc(start),
    )
    if quiet:
        result.update(preflight(samples, rate, center, target))
        return result
    trigger_seconds = trigger.timestamp() - start if trigger else None
    result.update(analyze(samples, rate, center, target, trigger_seconds))
    if trigger_seconds is not None:
        trigger_check(samples, rate, center, target, trigger_seconds, result)
    onset = start + result["candidate_start_seconds"]
    result.update(
        candidate_utc=utc(onset),
        trigger_utc=trigger.isoformat() if trigger else None,
        aligned_to_trigger=abs(onset - trigger.timestamp()) <= 1 if trigger else None,
    )
    result["matched"] = result["spectral_candidate"] and result["aligned_to_trigger"] is True
    return result


def self_test():
    rng = np.random.default_rng(20261218)
    rate = 225_001
    target = 1_500_100_000
    center = target - 80_000
    cases = {}
    for mode in ("noise", "100ms", "250ms", "spike", "off_band", "broadband", "stationary", "repeated", "stale",
                 "weak", "mistimed"):
        samples = rng.standard_normal(18 * rate, dtype=np.float32).view("c8") * 0.018

        def burst(start, seconds, offset=864):
            index = round(start * rate)
            t = np.arange(round(seconds * rate)) / rate
            level = 0.0015 if mode == "weak" else 0.004
            samples[index : index + len(t)] += level * np.exp(2j * np.pi * (target - center + offset) * t)

        if mode == "broadband":
            samples[4 * rate : 4 * rate + rate // 4] *= 10
        elif mode == "stationary":
            burst(0, 9)
        elif mode == "repeated":
            burst(3.8, 0.1)
            burst(4.5, 0.1)
        elif mode == "stale":
            samples[: 8 * 1_880] = np.tile(samples[:1_880], 8)
            burst(4.355, 0.25)
        elif mode != "noise":
            burst(4.355, {"100ms": 0.1, "spike": 0.01}.get(mode, 0.25), 7_500 if mode == "off_band" else 864)
        trigger = 5.5 if mode == "mistimed" else 4.355
        result = analyze(samples, rate, center, target, trigger)
        trigger_check(samples, rate, center, target, trigger, result)
        detected = result["spectral_candidate"]
        if result["coherent_candidate"] != (mode in ("100ms", "250ms", "weak")):
            raise ValueError(f"Unexpected coherent result for {mode}: {result}")
        if detected != (mode in ("100ms", "250ms", "mistimed")):
            raise ValueError(f"Unexpected result for {mode}")
        if mode == "stale" and result["checks"]["no_repeating_fifo"]:
            raise ValueError("Missed a frozen RTL stream")
        if detected and (abs(result["frequency_error_hz"] - 864) > 100
                         or abs(result["candidate_start_seconds"] - 4.355) > 0.04):
            raise ValueError(f"Wrong onset or frequency for {mode}")
        if detected and mode != "mistimed" and result["trigger_window"]["minimum_excess_db"] < 10:
            raise ValueError(f"Missed the timed burst for {mode}")
        if result["coherent_candidate"]:
            tone = result["coherent_diagnostic"]
            if abs(tone["frequency_error_hz"] - 864) > 2 * tone["bin_hz"]:
                raise ValueError(f"Incorrect coherent frequency for {mode}")
        cases[mode] = {"candidate": detected, "minimum_excess_db": result["minimum_excess_db"],
                       "coherent_candidate": result["coherent_candidate"]}
        if mode in ("noise", "stationary", "stale", "off_band"):
            quiet = preflight(samples, rate, center, target)
            if quiet["baseline_ok"] != (mode == "noise"):
                raise ValueError(f"Unexpected quiet check for {mode}")
            cases[mode]["baseline_ok"] = quiet["baseline_ok"]
    return cases


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("recording", type=Path, nargs="?")
    parser.add_argument("--target-hz", type=float)
    parser.add_argument("--burst-utc", type=datetime.fromisoformat, help="ISO 8601 trigger with UTC offset")
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--preflight", action="store_true", help="Inspect a quiet recording (4–300 seconds)")
    args = parser.parse_args()
    if args.self_test == bool(args.recording):
        parser.error("Specify a .iq recording or --self-test")
    if args.recording and args.target_hz is None:
        parser.error("--target-hz is required for recordings")
    if args.burst_utc and not args.burst_utc.tzinfo:
        parser.error("--burst-utc requires a timezone")
    if args.preflight and (args.burst_utc or args.self_test):
        parser.error("--preflight requires a separate baseline recording without --burst-utc")
    try:
        result = self_test() if args.self_test else verify(args.recording, args.target_hz, args.burst_utc, quiet=args.preflight)
    except (OSError, ValueError, KeyError, TypeError, OverflowError) as exc:
        parser.error(str(exc))
    print(json.dumps(result, indent=2, default=lambda value: value.item(), allow_nan=False))
    if not args.self_test and not result["baseline_ok" if args.preflight else "matched"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
