"""Blind validation of a two-frequency R820T LO sequence recorded on Pluto."""

import numpy as np


def read_iq(directory, name, samples):
    raw = np.fromfile(directory / (name + ".ci16"), dtype="<i2")
    if len(raw) != samples * 2:
        raise ValueError(f"Incomplete capture: {name}")
    # ADC saturation can create apparent harmonics inside the receiver.
    if raw.min() <= -2048 or raw.max() >= 2047:
        raise ValueError(f"Clipped 12-bit Pluto samples in {name}, reduce receiver gain")
    if not raw.any():
        raise ValueError(f"No samples above zero in {name}")
    return raw.astype(np.float32).view(np.complex64)


def spectra(directory, meta):
    """One coherent transform per dwell. Discard bins outside the two search bands."""
    low, high = sorted(set(meta["trials"][0]))
    labels, times, frequencies, paths = [], [], {}, []
    if len(meta["commands"]) != 2 * meta["key_pairs"]:
        raise ValueError("Incomplete tuning log")
    for index, group in enumerate(meta["trials"]):
        if len(group) != 16:
            raise ValueError("Expected eight pairs between each set of closed controls")
        paths.append(f"pre{index}")
        for i, offset in enumerate(group):
            if i % 2 == 0:
                if sorted(group[i:i + 2]) != [low, high]:
                    raise ValueError("Each pair must contain both keys")
                labels.append(1 if offset == low else -1)
            item = meta["commands"][len(times)]
            if item["center_hz"] != meta["frequency_hz"] + offset - meta["if_hz"]:
                raise ValueError("Tuner readback and key order disagree")
            freq = item["predicted_lo_hz"]
            if frequencies.setdefault(offset, freq) != freq:
                raise ValueError("PLL setting changed across repetitions")
            times.append((item["start_seconds"] + item["end_seconds"]) / 2)
            paths.append(f"on{index}-{i}")
        paths.append(f"post{index}")
    if len(labels) != meta["key_pairs"] or len(labels) < 32 or np.any(np.diff(times) <= 0):
        raise ValueError("Incomplete or unordered pair run")
    count = meta["blocks"] * 65536
    spacing = meta["sample_rate_hz"] / (2 * count)
    half = int(12000 / spacing)
    harmonic = meta.get("observe_harmonic", 1)
    keys = np.array([frequencies[low], frequencies[high]]) * harmonic - meta["center_hz"]
    bins = np.rint(keys[:, None] / spacing).astype(int) + np.arange(-half, half + 1)
    if np.max(abs(bins)) >= count:
        raise ValueError("Search bands exceed the captured span")
    window = np.hanning(count).astype(np.float32)

    def power(name):
        iq = read_iq(directory, name, count)
        return abs(np.fft.fft(iq * window, n=count * 2)[bins]) ** 2
    powers = np.stack([power(name) for name in paths]).reshape(-1, 18, 2, bins.shape[-1])
    return powers, np.array(labels), np.mean(np.reshape(times, (-1, 2)), axis=1), spacing


def windows(powers, width):
    total = np.cumsum(powers, axis=-1, dtype=np.float64)
    summed = np.maximum(total[..., width:] - total[..., :-width], 1e-15)
    return 10 * np.log10(summed / width)


def fit(powers, labels, times, spacing):
    # The first four pairs per group train a single clock offset, linear
    # drift and filter width. No later labels participate in this search.
    train = np.arange(len(labels)) % 8 < 4
    half = powers.shape[-1] // 2
    train_powers = powers[:, 1:9].reshape(-1, 2, 2, powers.shape[-1])
    elapsed = times - times.mean()
    best = None
    for width in (3, 9, 27, 81):
        if width > 3 and width * spacing > 100:
            break
        band = windows(train_powers, width)
        diff = (band[:, 0] - band[:, 1]) * labels[train, None, None] * np.array([1, -1])[:, None]
        # Normalize each bandwidth to its off-peak fluctuation. Clipping
        # limits the leverage of one exceptionally loud dwell.
        scale = max(np.median(abs(diff)) / 0.6745, 1e-9)
        # Break saturation ties using the untruncated training contrast.
        diff = np.clip(diff / scale, -6, 6) + diff * 1e-9
        radius = max(abs(elapsed))
        bound = int(min(2 * radius, 128) / spacing)
        step = max(1, width // 3)
        for drift in range(-(bound // step) * step, bound + 1, step):
            shifts = np.rint((drift / radius) * elapsed).astype(int)
            pad = abs(drift)
            size = diff.shape[-1] - 2 * pad
            total = np.zeros((2, size))
            for row, shift in zip(diff, shifts[train]):
                total += row[:, pad + shift:pad + shift + size]
            # Both positions must track. One coincident signal is insufficient.
            score = total.min(axis=0)
            index = int(np.argmax(score))
            if best is None or score[index] > best[0]:
                mid = index + pad + (width + 1) // 2
                best = score[index], width, mid + shifts, (mid - half) * spacing, drift * spacing / radius
    return best


def probability(values):
    """One-sided conditional randomization test, flipping whole pairs."""
    # Exact enumeration using two halves; larger captures use a reproducible
    # Monte Carlo randomization with the observed assignment included.
    if len(values) <= 32:
        def sums(v):
            s = np.zeros(1)
            for item in v:
                s = np.r_[s + item, s - item]
            return s
        a, b = map(sums, np.array_split(values, 2))
        hits = np.searchsorted(np.sort(-b), a - values.sum() + 1e-10, side="right")
        return hits.sum() / (len(a) * len(b))
    rng = np.random.default_rng(15322)
    hits = 0
    for _ in range(128):
        samples = (2 * rng.integers(2, size=(512, len(values))) - 1) @ values
        hits += np.count_nonzero(samples >= values.sum() - 1e-10)
    return (1 + hits) / 65537


def decode(powers, labels, times, spacing):
    _, width, bins, offset, slope = fit(powers, labels, times, spacing)
    held = np.flatnonzero(np.arange(len(labels)) % 8 >= 4)
    contrast, closed = [], []
    for i in held:
        band = powers[i // 8, :, :, bins[i] - width // 2:bins[i] + width // 2 + 1]
        db = 10 * np.log10(np.maximum(band.mean(axis=-1), 1e-15))
        start = 1 + 2 * (i % 8)
        diff = (db[start] - db[start + 1]) * [1, -1]
        contrast.append(diff)
        on = db[start:start + 2][::labels[i]].diagonal()
        closed.append(on - db[[0, -1]].mean(axis=0))
    # Pair order conveys one bit. Subtract at identical frequencies to
    # reject fixed receiver spurs, then combine complementary observations.
    expected = labels[held]
    raw = np.asarray(contrast)
    decoded = np.sign(raw.sum(axis=1))
    gains = raw * expected[:, None]
    p = probability(gains.mean(axis=1))
    quiet = np.mean(closed, axis=0)
    averages = gains.mean(axis=0)
    correct = int(np.sum(decoded == expected))
    passed = bool(p <= .001 and correct >= .75 * len(held)
                  and min(quiet) > 0 and min(averages) > 0)
    return dict(tracked=passed, cfo_hz=offset, drift_hz_s=slope, width_hz=width * spacing,
                expected=expected, decoded=decoded, correct=correct, p=p,
                paired_db=averages, closed_db=quiet)


def payload(bits, mask):
    whitening = np.frombuffer(bytes.fromhex(mask), dtype=np.uint8)
    n = 8 * len(whitening)
    if n > len(bits):
        raise ValueError("Message mask exceeds the number of held-out bits")
    if np.any(bits[:n] == 0):
        return None
    return (np.packbits(bits[:n] > 0) ^ whitening).tobytes()


def analyze_pairs(directory, meta):
    result = decode(*spectra(directory, meta))
    control = meta.get("closed_control", False)
    status = "TRACKED" if result["tracked"] else "UNVERIFIED"
    if control:
        status = "FALSE ALARM" if result["tracked"] else "CONTROL OK"
    print(f"{status} at harmonic {meta.get('observe_harmonic', 1)}: "
          f"training offset {result['cfo_hz']:+.2f} Hz, drift {result['drift_hz_s']:+.3f} Hz/s, "
          f"band {result['width_hz']:.1f} Hz")
    for field in ("expected", "decoded"):
        print(f"  {field} " + "".join({-1: "0", 1: "1", 0: "?"}[v] for v in result[field]))
    print(f"  held-out pair order {result['correct']}/{len(result['expected'])}, "
          f"one-sided randomization p={result['p']:.6g}")
    for reference in ("paired_db", "closed_db"):
        print(f"  {reference}: " + ", ".join(f"{db:+.2f}" for db in result[reference]))
    if mask := meta.get("message_mask"):
        received = payload(result["decoded"], mask)
        match = received == payload(result["expected"], mask)
        print(f"  message {received!r}, exact match: {match}")
        if not control and not match:
            return False
    return result["tracked"] != control
