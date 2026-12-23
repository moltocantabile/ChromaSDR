"""Independent Pluto recording and replay of R820T oscillator test frames."""

from contextlib import contextmanager
from datetime import datetime, timezone
import json
import math
import time

import numpy as np


LIMIT_HZ = 12_000


class Unverified(ValueError):
    """Valid recording, insufficient evidence for the requested frame."""


@contextmanager
def recording(path):
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("xb") as dest:
        try:
            yield dest
        except BaseException:
            # An empty or partial archive must not prevent a retry.
            path.unlink(missing_ok=True)
            raise


def fft_size(io_block, rate, seconds, tones):
    # Aim for six bins between tones to separate the Hann lobes from
    # nearby lines. Keep each window within 40% of a symbol so that the
    # middle-half measurements stay clear of the adjacent symbols.
    spacing = min(np.diff(tones))
    samples = round(rate * seconds)
    block = 1024
    while block < io_block and (block * 16 <= samples or (block * spacing < 6 * rate and block * 5 <= samples)):
        block *= 2
    if block * 5 > 2 * samples or block * spacing < 3 * rate:
        raise ValueError("Cannot resolve this tone spacing at the selected rate")
    return block


def capture(args, pluto, nominal_lo, io_block):
    target = args.frequency_hz * args.observe_harmonic
    order = args.tones - 1
    offsets = [-2900 + (i * 6600 + order // 2) // order for i in range(order + 1)]
    if args.tones == 4:
        # Keep the inner keys clear of the fixed line observed near 1,300 MHz.
        offsets = [-2900, -1250, 2050, 3700]
    if args.calibration:
        offsets = [-2900, 0, 3700]
    tones = [args.observe_harmonic * nominal_lo(args.frequency_hz + k) for k in offsets]
    with recording(args.output) as dest, pluto(args.pluto, target + args.pluto_offset_hz,
                                              args.gain_db) as (snapshot, center, rate):
        block = fft_size(io_block, rate, args.symbol_seconds, tones)
        # Overlap longer windows for at least eight time steps per symbol.
        hop = block
        while 8 * hop > round(rate * args.symbol_seconds):
            hop //= 2
        n = math.ceil(args.monitor_seconds * rate / io_block)
        spacing = rate / block
        low = math.floor((min(tones) - LIMIT_HZ - center) / spacing) - 8
        high = math.ceil((max(tones) + LIMIT_HZ - center) / spacing) + 8
        if low <= -block // 2 or high >= block // 2:
            raise ValueError("Monitor band exceeds Pluto span")
        bins = np.arange(low, high + 1)
        window = np.hanning(block).astype(np.float32)
        frames = 1 + (n * io_block - block) // hop
        levels = np.empty((frames, len(bins)), dtype=np.float32)
        clipped = np.empty(n, dtype=np.int32)
        tail = np.empty(0, dtype=np.complex64)
        written = 0
        arrivals = []
        start = datetime.now(timezone.utc).isoformat()
        origin = time.monotonic()
        scale = 2048 * window.sum()

        def consume(data):
            nonlocal tail, written
            index = len(arrivals)
            arrivals.append(time.monotonic() - origin)
            raw = np.frombuffer(data, dtype="<i2")
            clipped[index] = np.count_nonzero((raw >= 2047) | (raw <= -2048))
            iq = raw.astype(np.float32).view(np.complex64)
            if hop < block:
                iq = np.concatenate((tail, iq))
                tail = iq[hop - block:].copy()
            chunks = np.lib.stride_tricks.sliding_window_view(iq, block)[::hop]
            spectrum = np.fft.fft(chunks * window)[:, bins]
            levels[written:written + len(chunks)] = 20 * np.log10(np.maximum(abs(spectrum) / scale, 1e-10))
            written += len(chunks)
            if index == math.ceil(rate / io_block):
                print(f"READY: Pluto only, {n * io_block / rate - 1:.1f} seconds remaining", flush=True)

        snapshot(None, n, sink=consume)
        if written != frames:
            raise ValueError("Incorrect number of Pluto spectra")
        meta = dict(start_utc=start, sample_rate_hz=rate, center_hz=center, block=block,
                    io_block=io_block, hop=hop, first_bin=low,
                    lo_hz=args.frequency_hz, harmonic=args.observe_harmonic, tones_hz=tones,
                    tones=args.tones,
                    symbol_seconds=args.symbol_seconds, calibration=args.calibration, gain_db=args.gain_db)
        np.savez(dest, meta=json.dumps(meta), arrivals_seconds=arrivals, clipped=clipped,
                 levels_dbfs=levels.astype(np.float16))
    print(f"Recorded {n} blocks, {len(levels)} spectra, {clipped.sum()} clipped components: {args.output}", flush=True)


def crc8(data):
    crc = 0
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = ((crc << 1) ^ (0x07 if crc & 0x80 else 0)) & 255
    return crc


def transitions(excess, bands, start, width, keys, span=.5):
    """Locate changes in tone preference between neighboring slot centers."""
    edges = []
    for i in range(1, len(keys)):
        old, new = keys[i - 1], keys[i]
        if old == new:
            continue
        first = start + round((i - span) * width)
        last = start + round((i + span) * width)
        rows = excess[first:last, :]
        contrast = rows[:, bands[old]].max(axis=1) - rows[:, bands[new]].max(axis=1)
        balance = np.cumsum(contrast)
        peak = int(balance.argmax())
        if balance[peak] > max(0, balance[-1]):
            edges.append((i, first + peak + 1))
    return np.asarray(edges).reshape(-1, 2)


def decode(meta, levels, clipped):
    rate = meta["sample_rate_hz"]
    aperture = meta["block"] / rate
    dt = meta.get("hop", meta["block"]) / rate
    width = meta["symbol_seconds"] / dt
    if round(width) < 4:
        raise ValueError("Insufficient time resolution for the requested symbol period")
    calibration = meta["calibration"]
    order = meta.get("tones", 2)
    if order not in (2, 4, 8):
        raise ValueError("Unsupported number of FSK tones")
    preamble = [0, 1, 2] if calibration else [0, order - 1] * 4
    count = len(preamble)
    quarter = round(width / 4)
    quiet = math.ceil(.5 / dt)
    if len(levels) < count * width + 3 * quiet:
        raise ValueError("Recording is too short for both controls and a preamble")
    if np.any(clipped):
        raise ValueError("Clipped monitor samples, reduce Pluto RX gain")
    if not np.all(np.isfinite(levels)) or (levels.max(axis=1) < -180).any():
        raise ValueError("Missing monitor power data")

    # Compare each frequency to the initial quiet observation as well as the
    # local floor. Keep only the middle half of a slot to allow tuner settling.
    floor = np.maximum(np.median(levels[:quiet], axis=0), np.median(levels, axis=1)[:, None])
    excess = levels - floor
    exact = (np.array(meta["tones_hz"]) - meta["center_hz"]) * aperture - meta["first_bin"]
    if not calibration and "tones" not in meta:
        exact = exact[[0, 2]]  # Legacy archives also stored the center calibration tone.
    if len(exact) != (3 if calibration else order):
        raise ValueError("Inconsistent tone count")
    center = np.rint(exact).astype(int)
    limit = int(LIMIT_HZ * aperture)
    if center.min() - limit < 4 or center.max() + limit + 4 >= levels.shape[1]:
        raise ValueError("Monitor archive does not cover required frequencies")
    offsets = np.arange(-limit, limit + 1)
    times = np.arange(quiet + quarter, len(levels) - round(count * width) - quiet)
    # Use only the known preamble to fit timing and a common frequency
    # displacement. A constant line cannot produce alternating margins.
    windows = np.lib.stride_tricks.sliding_window_view(excess, 2 * quarter, axis=0)
    mid = np.median(windows[quarter:len(levels) - 3 * quarter + 1], axis=-1)
    best = None
    for begin in range(0, len(times), 256):
        starts = times[begin:begin + 256]
        weakest = np.full((len(starts), len(offsets)), np.inf, dtype=np.float32)
        total = np.zeros_like(weakest)
        for i, key in enumerate(preamble):
            rows = mid[starts + round(i * width)]
            values = [rows[:, k - limit:k + limit + 1] for k in center]
            other = np.maximum.reduce([v for j, v in enumerate(values) if j != key])
            strength = values[key]
            margin = strength - other
            weakest = np.minimum(weakest, np.minimum(strength - 10, margin - 6))
            total += strength
        score = weakest + total / count
        # The first key can already be present while the tuner initializes.
        # Penalize an earlier opposite key, as in a repeated 0x55 payload.
        other = np.zeros_like(total)
        for back in range(1, min(8, round(quiet / width)) + 1):
            prior = mid[np.maximum(0, starts - round(back * width))]
            for k in center[1:]:
                np.maximum(other, prior[:, k - limit:k + limit + 1], out=other)
        score -= np.maximum(0, other - 10)
        row, col = np.unravel_index(np.argmax(score), score.shape)
        if best is None or score[row, col] > best[0]:
            best = score[row, col], starts[row], offsets[col]
    _, start, cfo = best
    # Interpolate the preamble's Hann lobes in linear amplitude. Recover
    # offsets against the unrounded PLL positions, even at coarse resolution.
    estimates = []
    for i, key in enumerate(preamble):
        at = start + round(i * width)
        peak = center[key] + cfo
        peak += int(mid[at, peak - 1:peak + 2].argmax()) - 1
        db = np.median(levels[at + quarter:at + 3 * quarter, peak - 1:peak + 2], axis=0)
        left, top, right = 10 ** (db / 20)
        frac = 2 * (right - left) / (2 * top + left + right)
        estimates.append(peak + float(frac) - exact[key])
    cfo = float(np.median(estimates))
    center = np.rint(exact + cfo).astype(int)
    # Cover slow drift and one bin of spectral rounding. Never search the
    # payload for timing, frequency, message content or a passing CRC.
    drift = max(1, round(96 * aperture))
    bands = center[:, None] + np.arange(-drift, drift + 1)
    # A median slot score has a flat optimum while the center samples
    # remain between edges. Resolve that timing ambiguity on the preamble.
    edges = transitions(excess, bands, start, width, preamble, span=.75)
    if len(edges) < count // 2:
        raise Unverified("Insufficient preamble transitions")
    start = round(np.median(edges[:, 1] - width * edges[:, 0]))
    if start < quiet + quarter:
        raise Unverified("Insufficient quiet time before frame")
    # Round absolute positions separately so a fractional symbol clock
    # never accumulates a whole window of timing error.
    indices = start + np.rint(np.arange(120) * width).astype(int)
    samples = mid[indices[indices < len(mid)], :][:, bands].max(axis=2)
    winners = samples.argmax(axis=1)
    if winners[:count].tolist() != preamble:
        raise Unverified("No matching preamble")
    if calibration:
        symbols, payload = 3, None
    else:
        depth = order.bit_length() - 1
        shifts = np.arange(depth - 1, -1, -1)
        bits = ((winners[count:, None] >> shifts) & 1).flatten()
        if len(bits) < 8 or not 1 <= (length := int(np.packbits(bits[:8])[0])) <= 12:
            raise Unverified("No valid frame length after preamble")
        bit_count = (2 + length) * 8
        symbols = count + math.ceil(bit_count / depth)
        if len(winners) < symbols:
            raise Unverified("Truncated payload")
        if bits[bit_count:(symbols - count) * depth].any():
            raise Unverified("Nonzero FSK pad bits")
        frame = np.packbits(bits[:bit_count]).tobytes()
        if crc8(frame[:-1]) != frame[-1]:
            raise Unverified("CRC mismatch")
        try:
            payload = frame[1:-1].decode("utf-8")
        except UnicodeDecodeError as error:
            raise Unverified("Invalid UTF-8 after CRC") from error
    end = start + round(symbols * width)
    if end + quarter + quiet > len(levels):
        raise Unverified("Insufficient quiet time after frame")
    ordered = np.sort(samples[:symbols], axis=1)
    strength = ordered[:, -1].min()
    margin = np.min(ordered[:, -1] - ordered[:, -2])
    if strength < 10 or margin < 6:
        raise Unverified(f"Insufficient slot strength {strength:.1f} dB or margin {margin:.1f} dB")
    def control(pos):
        return np.median(excess[pos:pos + quiet, :][:, bands], axis=0).max()
    before = control(start - quarter - quiet)
    after = control(end + quarter)
    if max(before, after) >= 10:
        raise Unverified(f"Carrier outside frame: pre {before:.1f} dB, post {after:.1f} dB")
    result = dict(message=payload, start_seconds=float(start * dt), symbols=symbols,
                  nominal_symbols_per_second=1 / meta["symbol_seconds"],
                  cfo_hz=float(cfo / aperture), min_strength_db=float(strength), min_margin_db=float(margin),
                  pre_db=float(before), post_db=float(after))
    if not calibration:
        result.update(tones=order, nominal_bits_per_second=depth / meta["symbol_seconds"])
        # Descriptive measurement only, after payload, CRC and controls.
        observed = transitions(excess, bands, start, width, winners[:symbols])
        if len(observed) >= 8:
            period, _ = np.polyfit(observed[:, 0], observed[:, 1] * dt, 1)
            result.update(measured_symbols_per_second=float(1 / period), transitions=len(observed))

    # Tuner initialization and shutdown can extend either outside key.
    # Estimate these edges separately from the decoder clock.
    def edge(at, key, rising):
        half = round(width / 2)
        reach = max(half, round(.125 / dt))
        begin = at - (reach if rising else half)
        power = excess[begin:begin + half + reach, :][:, bands[key]].max(axis=1)
        active = power >= max(10, strength / 2)
        error = np.cumsum(np.where(active == rising, 1, -1))
        split = int(error.argmin()) + 1
        if error[split - 1] < min(0, error[-1]):
            return begin + split

    first = edge(start, winners[0], True)
    last = edge(end, winners[symbols - 1], False)
    if first is not None and last is not None:
        result.update(active_seconds=float((last - first) * dt), spectrum_seconds=float(dt))
    return result


def analyze(path):
    with np.load(path, allow_pickle=False) as saved:
        meta = json.loads(saved["meta"].item())
        arrivals = saved["arrivals_seconds"]
        levels = saved["levels_dbfs"].astype(np.float32)
        clipped = saved["clipped"]
        io_block = meta.get("io_block", meta["block"])
        hop = meta.get("hop", meta["block"])
        expected_clips = len(arrivals) if "hop" in meta else len(levels)
        if (len(arrivals) < 2 or len(arrivals) * io_block != (len(levels) - 1) * hop + meta["block"]
                or len(clipped) != expected_clips or np.any(np.diff(arrivals) <= 0)):
            raise ValueError("Missing or disordered monitor blocks")
    print(f"Pluto RX {meta['center_hz']} Hz, {meta['sample_rate_hz']} S/s, {meta['start_utc']}, "
          f"maximum host interval {np.max(np.diff(arrivals)) * 1000:.1f} ms")
    try:
        result = decode(meta, levels, clipped)
    except Unverified as reason:
        print(f"UNVERIFIED: {reason}")
        return False
    print("CALIBRATION" if meta["calibration"] else "FRAME CRC OK", json.dumps(result))
    return True


def self_test(nominal_lo, io_block):
    from contextlib import redirect_stdout
    from io import StringIO
    from pathlib import Path
    from tempfile import TemporaryDirectory
    from types import SimpleNamespace
    from unittest import TestCase

    check = TestCase()
    with TemporaryDirectory() as directory:
        path = Path(directory) / "monitor.npz"
        with check.assertRaises(KeyboardInterrupt), recording(path):
            raise KeyboardInterrupt
        check.assertFalse(path.exists())
        with recording(path) as dest:
            dest.write(b"first")
        with check.assertRaises(FileExistsError), recording(path):
            pass
        check.assertEqual(path.read_bytes(), b"first")
    check.assertEqual(crc8(b"123456789"), 0xf4)
    rng = np.random.default_rng(8141)
    # Synthetic Pluto blocks at an offset from the symbol clock. The payload
    # repeats the preamble to exercise acquisition without a known start time.
    rate = 2_097_151
    body = "".join(f"{byte:08b}" for byte in b"\x03UU9\x3c")
    sample = np.arange(io_block)
    rates = (8, 16, 32, 48, 64, 80, 96, 100, 128, 160, 192, 256)
    fixtures = [(baud, 2, (1, 4)[index % 2], "") for index, baud in enumerate(rates)]
    fixtures += [(128, 4, 4, ""), (128, 8, 4, ""), (160, 8, 4, ""), (192, 8, 4, ""),
                 (96, 8, 4, "pad"), (128, 4, 4, "CRC")]
    for baud, order, harmonic, fault in fixtures:
        seconds = 1 / baud
        depth = order.bit_length() - 1
        symbols = [0, order - 1] * 4
        symbols += [int(body[i:i + depth].ljust(depth, "0"), 2) for i in range(0, len(body), depth)]
        if fault:
            symbols[-1] ^= 1
        keys = np.array(symbols)
        tones = np.linspace(324_997_100, 325_003_700, order)
        if order == 4:
            tones[1:3] = [324_998_750, 325_002_050]
        pll = np.rint(tones / 109.86328125) * 109.86328125
        hz = harmonic * (pll - 325_000_000 + 625) - 250_000
        carrier = 100 * np.exp(2j * np.pi * hz[:, None] * sample / rate)

        @contextmanager
        def fake_pluto(uri, center, gain):
            def read(_, count, sink):
                for i in range(count):
                    t = (i * io_block + sample) / rate
                    slot = np.floor((t - .8624) / seconds).astype(int)
                    active = (t >= .8624 - .063) & (t < .8624 + len(keys) * seconds + .009)
                    iq = carrier[keys[slot.clip(0, len(keys) - 1)], sample] * active
                    if order == 8 and baud >= 160:
                        # A fixed line 10 dB stronger than the keyed signal
                        # sits about 1 kHz from the third tone.
                        iq *= 10 ** (-10 / 20)
                        iq += 100 * np.exp(2j * np.pi * (hz[2] + 1100) * t)
                    raw = rng.normal(0, 100, io_block * 2) + iq.view(float)
                    sink(raw.astype("<i2").tobytes())
            yield read, center, rate

        with TemporaryDirectory() as directory:
            args = SimpleNamespace(output=Path(directory) / "fast.npz", frequency_hz=325_000_000, tones=order,
                                   pluto_offset_hz=250_000, gain_db=56, pluto="fixture", calibration=False,
                                   observe_harmonic=harmonic, symbol_seconds=seconds,
                                   monitor_seconds=1.75 + len(keys) * seconds)
            with redirect_stdout(StringIO()):
                capture(args, fake_pluto, nominal_lo, io_block)
            with np.load(args.output, allow_pickle=False) as saved:
                meta = json.loads(saved["meta"].item())
                levels = saved["levels_dbfs"].astype(np.float32)
                if fault:
                    check.assertRaisesRegex(Unverified, fault, decode, meta, levels, saved["clipped"])
                    continue
                result = decode(meta, levels, saved["clipped"])
                check.assertEqual(result["message"], "UU9")
                check.assertAlmostEqual(result["cfo_hz"], 625 * harmonic, delta=100)
                check.assertAlmostEqual(result["measured_symbols_per_second"], baud, delta=.01 * baud)
                check.assertAlmostEqual(result["active_seconds"], len(keys) * seconds + .072,
                                        delta=2 * result["spectrum_seconds"])
                check.assertEqual(len(saved["arrivals_seconds"]) * io_block,
                                  (len(saved["levels_dbfs"]) - 1) * meta["hop"] + meta["block"])
    meta = dict(center_hz=1300250000, tones_hz=[1299988477, 1299999902, 1300014844],
                sample_rate_hz=2_097_151, block=65536, first_bin=-8750)
    bins = np.rint((np.array(meta["tones_hz"]) + 2600 - meta["center_hz"]) / 32).astype(int) - meta["first_bin"]
    for seconds in (.25, .5):
        for calibration in (True, False):
            meta.update(symbol_seconds=seconds, calibration=calibration)
            body = b'\x02OK'
            frame = b'\x55' + body + bytes([crc8(body)])
            keys = [0, 1, 2] if calibration else 2 * np.unpackbits(np.frombuffer(frame, dtype=np.uint8))
            width = int(32 * seconds)
            levels = rng.normal(-80, 2, (75 + width * len(keys), 1850)).astype(np.float32)
            quiet = np.zeros(len(levels))
            levels[:, bins[0] - 95] = -25  # fixed unrelated carrier
            check.assertRaises(ValueError, decode, meta, levels, quiet)
            for i, key in enumerate(keys):
                start = 35 + width * i
                peak = bins[key] + round(3 * i / len(keys)) - 1
                levels[start + 1:start + width, peak - 1:peak + 2] = [-50, -44, -50]
            result = decode(meta, levels, quiet)
            check.assertEqual(result["message"], None if calibration else "OK")
            check.assertLess(abs(result["start_seconds"] - 35 / 32), seconds / 2)
            check.assertRaises(ValueError, decode, meta, levels, quiet + 1)
            tail = levels.copy()
            tail[-40:, bins[0]] = -30
            check.assertRaises(ValueError, decode, meta, tail, quiet)
            if not calibration:
                levels[start:start + width, :] = -79
                levels[start:start + width, bins[2 - keys[-1]]] = -40
                check.assertRaisesRegex(ValueError, "CRC", decode, meta, levels, quiet)
    print("PASS: Pluto monitor preamble, 2/4/8-FSK, 2–256 symbols/s, calibration, padding, CRC and quiet controls")
