#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5", "scipy==1.18.1"]
# ///
"""Look for a repeated RDS programme identifier in one saved broadcast recording.

uv run --python 3.12 scripts/rds-weak-pi.py capture.cu8 --rate 1024000 --offset 250000
uv run --python 3.12 scripts/rds-weak-pi.py --self-test

Use continuous CU8, little-endian complex float32 .iq or real FM multiplex .f32.
Analyzes 8–120 whole seconds, ignoring the trailing fractional second. Assumes
one station and a constant sample clock. A candidate is a statistical lead.
It does not establish CRC-valid groups, station metadata or reception.
The permutation tail fraction assumes exchangeable bit positions within
four-group chunks. Interference, repeated samples and repeated searches may
violate that model. Confirm any lead on a separate recording with a decoder.
"""

import argparse
import json
from pathlib import Path

import numpy as np
from scipy import fft

BIT_HZ = 1187.5
RATE = 9500  # Eight samples per bit.
GROUP = 104
WINDOW = 27  # Previous differential symbol plus a 26-bit block.
LEFT, RIGHT = np.triu_indices(WINDOW, 1)


def templates():
    """Enumerate all 16-bit IDs with checkword and A offset, then differential encode."""
    data = np.arange(65536, dtype=np.uint32) << 10
    check = data.copy()
    for bit in range(25, 9, -1):
        check ^= (check >> bit) * (0x5B9 << (bit - 10))
    words = data | (check ^ 0xFC)
    signs = np.ones((len(words), WINDOW), dtype=np.float32)
    signs[:, 1:] = 1 - 2 * ((words[:, None] >> np.arange(25, -1, -1)) & 1)
    signs = signs.cumprod(axis=1)
    pairs = np.empty((len(words), len(LEFT)), dtype=np.float32)
    for start in range(0, len(words), 2048):
        block = signs[start:start + 2048]
        pairs[start:start + len(block)] = block[:, LEFT] * block[:, RIGHT]
    return signs, pairs


def baseband(path, rate, offset, bw):
    """Channelize in one-second chunks. Integer-Hz tuning preserves phase at joins."""
    dtype = {".cu8": np.dtype("u1"), ".iq": np.dtype("<c8"), ".f32": np.dtype("<f4")}.get(path.suffix)
    if dtype is None or not path.is_file():
        raise ValueError("Provide an existing .cu8, .iq or .f32 file.")
    multiplex = path.suffix == ".f32"
    if not 128000 <= rate <= 3200000:
        raise ValueError("Specify a sample rate in 128000–3200000 Hz.")
    if multiplex and offset:
        raise ValueError("A multiplex recording is already demodulated. Use zero offset.")
    if not multiplex and (not 65000 <= bw <= 115000 or abs(offset) + bw + 6000 > rate / 2):
        raise ValueError("The 65–115 kHz IF half-width, offset and 6 kHz skirt must fit the capture.")
    stride = 2 if path.suffix == ".cu8" else 1
    samples, extra = divmod(path.stat().st_size, stride * dtype.itemsize)
    seconds = samples // rate
    if extra or not 8 <= seconds <= 120:
        raise ValueError("Expected 8–120 whole seconds of complete samples.")
    raw = np.memmap(path, mode="r", dtype=dtype).reshape(-1, stride)
    freq = np.arange(-128000, 128000)
    mask = np.clip((bw + 6000 - abs(freq)) / 12000, 0, 1).astype("f4")
    indices = (freq + offset) % rate
    chunks = []
    for second in range(seconds):
        x = raw[second * rate:(second + 1) * rate].ravel()
        if not np.isfinite(x).all():
            raise ValueError("Non-finite sample.")
        if multiplex:
            mpx = x
        else:
            iq = x.astype("f4").view("c8") if stride == 2 else x.copy()
            iq -= iq.mean()
            channel = fft.ifft(fft.ifftshift(fft.fft(iq, overwrite_x=True)[indices] * mask))
            mpx = np.angle(channel * np.roll(channel, 1).conj())
        band = fft.rfft(mpx)[57000 - RATE // 2:57000 + RATE // 2]
        chunks.append(fft.ifft(fft.ifftshift(band)))
    z = np.concatenate(chunks)
    if not np.isfinite(z).all():
        raise ValueError("Overflow in demodulation.")
    return z


def matched(z):
    # Half-bit biphase pulse pair, shaped by the square root of a raised cosine.
    f = fft.fftfreq(len(z), 1 / RATE) / BIT_HZ
    response = 1j * np.sin(np.pi * f / 2) * np.cos(np.pi * f / 4) * (abs(f) < 2)
    y = fft.ifft(fft.fft(z) * response.astype("c8"))
    chunks = y.reshape(-1, RATE // 2)
    chunks /= np.maximum(np.sqrt((abs(chunks) ** 2).mean(axis=1))[:, None], 1e-12)
    y /= np.maximum(1, abs(y) / 2.8)
    return y


def sample(y, ppm, groups):
    times = np.arange(groups * GROUP) * 8 * (1 - ppm * 1e-6)
    positions = times[None, :] + np.arange(8)[:, None]
    i = positions.astype(np.int32)
    w = (positions - i).astype("f4")
    return (y[i] * (1 - w) + y[i + 1] * w).reshape(8, groups, GROUP)


def extend(groups):
    return np.concatenate([groups[:, :-1], groups[:, 1:, :WINDOW - 1]], axis=2)


def covariance(groups):
    # Fold all 351 symbol pair products. A constant phase cancels in each product.
    y = extend(groups)
    matrix = (y.swapaxes(1, 2).conj() @ y).real
    k = np.arange(GROUP)[:, None]
    rows = matrix[:, LEFT + k, RIGHT + k]
    rows -= rows.mean(axis=1, keepdims=True)
    return rows


def fit(y, seconds, pairs):
    # Shortlist the strongest periodic windows before scoring the full codebook.
    n = (len(y) // 8 - 32) // GROUP
    step = 0.24e6 / (seconds * BIT_HZ)
    rows, keys = [], []
    for ppm in np.r_[0.0, np.arange(-90, 91, step)]:
        scores = covariance(sample(y, ppm, n)).reshape(-1, len(LEFT))
        for i in np.argsort((scores ** 2).sum(axis=1))[-12:]:
            rows.append(scores[i])
            keys.append((float(ppm), *divmod(int(i), GROUP)))
    rows = np.asarray(rows)
    best = np.argsort((rows ** 2).sum(axis=1))[-128:]
    table = rows[best] @ pairs.T
    timing, pi = np.unravel_index(table.argmax(), table.shape)
    return int(pi), keys[best[timing]]


def search(z, book):
    """Train on the first 60%, with an independent filtering pass after the split."""
    signs, pairs = book
    seconds = len(z) // RATE
    split = int(seconds * 0.60) * RATE
    training = matched(z[:split])
    pi, (ppm, phase, pos) = fit(training, seconds, pairs)
    # Preserve the original clock and frame origin. Skip more than one group at the join.
    n = (len(z) // 8 - 32) // GROUP
    start = int(np.ceil(split / (8 * GROUP))) + 2
    y = np.concatenate([training, matched(z[split:])])
    test = sample(y, ppm, n)[phase:phase + 1, start:]
    hypotheses = pairs @ covariance(test)[0, pos]
    template_rank = int((hypotheses >= hypotheses[pi]).sum())
    windows = np.arange(GROUP)[:, None] + np.arange(WINDOW)
    energy = abs(extend(test)[0][:, windows] @ signs[pi]) ** 2
    energy -= energy.mean(axis=1, keepdims=True)
    # Compare the frozen prediction with 20,000 random shifts of four-group chunks.
    count = len(energy) // 4
    blocks = energy[:count * 4].reshape(count, 4, GROUP).sum(axis=1)
    scores = blocks.sum(axis=0)
    frame_rank = int((scores >= scores[pos]).sum())
    shifts = np.random.default_rng(24567).integers(0, GROUP, size=(20000, count))
    null = blocks[np.arange(count), shifts].sum(axis=1)
    zscore = float((scores[pos] - null.mean()) / max(null.std(), 1e-12))
    tail = (1 + int((null >= scores[pos]).sum())) / (len(null) + 1)
    accepted = pi != 0 and template_rank == frame_rank == 1 and zscore >= 6 and tail <= 0.0001
    return dict(candidate_pi=f"{pi:04X}" if accepted else None, metadata_verified=False,
                analyzed_seconds=seconds, training_seconds=split // RATE, test_groups=count * 4,
                template_rank=template_rank, frame_rank=frame_rank, permutation_z=round(zscore, 3),
                permutation_tail=round(tail, 7))


def self_test():
    book = templates()
    # Fixed, precomputed A words for two different IDs. Remaining group bits are random.
    # The fixture uses rectangular half-bits and a nonzero clock error and carrier offset.
    rng = np.random.default_rng(17017)
    t = np.arange(20 * RATE) / RATE
    bits = rng.integers(0, 2, (230, GROUP))
    timing = ((t * BIT_HZ * 1.000027 + 0.37) * 2).astype(int)
    noise = (rng.normal(size=t.size) + 1j * rng.normal(size=t.size)) / np.sqrt(2)

    def synthetic(first, last):
        for s, word in [(slice(0, 137), first), (slice(137, None), last)]:
            bits[s, 31:57] = (word >> np.arange(25, -1, -1)) & 1
        symbols = np.cumprod(1 - 2 * bits.ravel())
        return symbols[timing // 2] * (1 - 2 * (timing % 2)) * np.exp(2j * np.pi * 1.8 * t)

    signal = synthetic(0x3106AD2, 0x3106AD2)
    cases = [
        ("clean", signal, "C41A"),
        ("impaired", synthetic(0x18805B5, 0x18805B5) + 6 * noise, "6201"),
        ("changed_id", synthetic(0x3106AD2, 0x18805B5), None),
        ("noise", noise, None),
        ("periodic", np.exp(2j * np.pi * 1375 * t) + 0.05 * noise, None),
        ("silence", np.zeros_like(noise), None),
    ]
    results = {}
    for label, samples, expected in cases:
        result = search(samples, book)
        if result["candidate_pi"] != expected:
            raise ValueError(f"Unexpected {label} result {result}")
        results[label] = result
    return results


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("file", type=Path, nargs="?")
    parser.add_argument("--rate", type=int, help="Recorded sample rate in Hz")
    parser.add_argument("--offset", type=int, default=0, help="Station minus recorded center in Hz")
    parser.add_argument("--bw", type=int, default=90000, help="IF half-width in Hz")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test == bool(args.file) or (args.file and args.rate is None):
        parser.error("Specify FILE --rate HZ or --self-test.")
    try:
        if args.self_test:
            result = self_test()
        else:
            z = baseband(args.file, args.rate, args.offset, args.bw)
            result = search(z, templates())
    except (OSError, ValueError, OverflowError) as exc:
        parser.error(str(exc))
    print(json.dumps(result, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
