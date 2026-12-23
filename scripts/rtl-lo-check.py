#!/usr/bin/env python3
"""Measure R820T LO leakage against a Pluto RX using key changes and closed controls.

Use a cleared test frequency or a shielded path. Live measurement changes the
tuner LO and may radiate. Use --analyze to recheck captures without devices.
--observe-harmonic affects only the separate Pluto receiver. A match at a
harmonic does not establish reception at the fundamental or radiated power.
--key-pairs reserves the last four of each eight pairs for validation.
--blocks 16 and --key-pairs 32 uses 288 MiB of raw Pluto samples.
Requires NumPy. Capture also needs libiio v1 and librtlsdr. Set LIBIIO_PATH
and LIBRTLSDR_PATH if the libraries are outside standard search paths.
"""

import argparse
import ctypes as c
import ctypes.util
import json
import os
from pathlib import Path
import shutil
import signal
import sys
from tempfile import TemporaryDirectory
import time
from contextlib import contextmanager, nullcontext
from zipfile import BadZipFile

import numpy as np

if __name__ == "__main__":
    sys.dont_write_bytecode = True
import rtl_lo_driver as driver
from rtl_lo_driver import IF_HZ
import rtl_lo_tracking as tracking

RATE = 2_097_152
BLOCK = 65_536


def library(env, name, fallback):
    return c.CDLL(os.getenv(env) or ctypes.util.find_library(name) or fallback)


def checked_pointer(value, name):
    # iio_err() represents an errno in the highest 4095 pointer values.
    if not value or value < 4096 or value >= c.c_void_p(-4095).value:
        raise RuntimeError(f"iio_{name} failed ({c.c_ssize_t(value or 0).value})")
    return value


@contextmanager
def pluto(uri, center, gain):
    lib = library("LIBIIO_PATH", "iio", "/Library/Frameworks/iio.framework/iio")
    p, s, n = c.c_void_p, c.c_char_p, c.c_size_t

    def bind(name, result, *signature):
        fn = getattr(lib, "iio_" + name, None)
        if fn is None:
            raise RuntimeError(f"libiio is missing iio_{name}")
        fn.argtypes, fn.restype = signature, result

        def call(*args):
            value = fn(*args)
            if result == p:
                return checked_pointer(value, name)
            if result == c.c_ssize_t and value < 0:
                raise RuntimeError(f"iio_{name} failed ({value})")
            return value
        return call

    channel = bind("device_find_channel", p, p, s, c.c_bool)
    find = bind("context_find_device", p, p, s)
    attr = bind("channel_find_attr", p, p, s)
    write = bind("attr_write_raw", c.c_ssize_t, p, s, n)
    read = bind("attr_read_raw", c.c_ssize_t, p, s, n)
    start = bind("block_start", p, p)
    end = bind("block_end", p, p)
    create = bind("buffer_create_stream", p, p, n, n, p)
    next_block = bind("stream_get_next_block", p, p)
    destroy = bind("stream_destroy", None, p)

    def setting(ch, key, value):
        attribute = attr(ch, key.encode())
        raw = str(value).encode()
        write(attribute, raw, len(raw))
        buf = c.create_string_buffer(128)
        count = read(attribute, buf, len(buf))
        return buf.raw[:count].decode().strip(" \n\x00")

    ctx = bind("create_context", p, p, s)(None, uri.encode())
    try:
        phy = find(ctx, b"ad9361-phy")
        rx = channel(phy, b"voltage0", False)
        setting(rx, "rf_port_select", "A_BALANCED")
        actual_rate = int(setting(rx, "sampling_frequency", RATE))
        setting(rx, "rf_bandwidth", 1_800_000)
        setting(rx, "gain_control_mode", "manual")
        actual_gain = setting(rx, "hardwaregain", gain)
        actual_center = int(setting(channel(phy, b"altvoltage0", True), "frequency", center))
        if abs(actual_rate - RATE) > 4 or abs(actual_center - center) > 10:
            raise RuntimeError(f"Pluto readback: {actual_rate} S/s, {actual_center} Hz")
        print(f"Pluto RX {actual_center} Hz, {actual_rate} S/s, gain {actual_gain}", flush=True)
        dev = find(ctx, b"cf-ad9361-lpc")
        buf = bind("device_get_buffer", p, p, c.c_uint)(dev, 0)
        count = bind("device_get_channels_count", c.c_uint, p)(dev)
        mask = bind("create_channels_mask", p, c.c_uint)(count)
        try:
            for key in (b"voltage0", b"voltage1"):
                bind("channel_enable", None, p, p)(channel(dev, key, False), mask)
            if bind("device_get_sample_size", c.c_ssize_t, p, p)(dev, mask) != 4:
                raise RuntimeError("Expected signed 16-bit I and Q")

            def snapshot(path, blocks, *, keyed=False, sink=None):
                with (path.open("xb") if sink is None else nullcontext()) as out:
                    # A fresh stream per command. In keyed runs discard an
                    # entire ring before assigning any samples to that key.
                    depth, skip = (4, 4) if keyed else (16, 2)
                    stream = create(buf, depth, BLOCK, mask)
                    try:
                        for index in range(blocks + skip):
                            block = next_block(stream)
                            first = start(block)
                            if end(block) - first != BLOCK * 4:
                                raise RuntimeError("Unexpected IIO block length")
                            if index >= skip:
                                data = c.string_at(first, BLOCK * 4)
                                if sink is None:
                                    out.write(data)
                                else:
                                    sink(data)
                    finally:
                        destroy(stream)

            time.sleep(0.2)
            yield snapshot, actual_center, actual_rate
        finally:
            bind("channels_mask_destroy", None, p)(mask)
    finally:
        bind("context_destroy", None, p)(ctx)


def key_schedule(keys, pairs, seed, message=b""):
    # Randomize *within* each pair, keeping the local time and gain
    # distributions matched. Reopen after eight pairs for closed controls.
    rng = np.random.default_rng(seed)
    order = rng.integers(2, size=(pairs // 8, 8))
    mask = None
    if message:
        # Keep randomized pair order even for repeated payload symbols.
        # Only the whitening mask is saved for the receiver, not the text.
        bits = np.unpackbits(np.frombuffer(message, dtype=np.uint8))
        mask = np.packbits(1 - order[:, 4:].ravel()[:len(bits)]).tobytes().hex()
        order[:, 4:].flat[:len(bits)] ^= bits
    keys = sorted(keys)
    return ([[key for rev in group for key in (keys[::-1] if rev else keys)] for group in order],
            mask)


@contextmanager
def tuner(args):
    if args.closed_control:
        def closed(requested):
            return dict(center_hz=requested, predicted_lo_hz=nominal_lo(requested + IF_HZ))
        yield dict(mode="closed"), closed
        return
    rtl = library("LIBRTLSDR_PATH", "rtlsdr", "librtlsdr.dylib")
    index = rtl.rtlsdr_get_index_by_serial(args.serial.encode())
    if index < 0:
        raise RuntimeError(f"RTL serial {args.serial} unavailable")
    dev = c.c_void_p()
    if rtl.rtlsdr_open(c.byref(dev), index) or not dev:
        raise RuntimeError("Cannot open RTL")
    try:
        setup = driver.setup(rtl, dev, args.drive)
        if args.no_dither:
            set_dither = getattr(rtl, "rtlsdr_set_dithering", None)
            if not set_dither or set_dither(dev, 0) != 0:
                raise RuntimeError("RTL driver cannot disable PLL dithering")
        def tune(requested):
            info = driver.tune(rtl, dev, requested)
            if info["cached_pll_hz"] is None:
                info["predicted_lo_hz"] = nominal_lo(requested + IF_HZ, setup["tuner_xtal_hz"])
            return info
        yield setup, tune
    finally:
        if rtl.rtlsdr_close(dev):
            raise RuntimeError("RTL close failed")


def capture(args):
    args.output.mkdir(parents=True, exist_ok=False)
    center = args.frequency_hz * args.observe_harmonic + args.pluto_offset_hz
    keyed = bool(args.key_pairs)
    windows = args.key_pairs // 8 * 18 if keyed else args.trials * 5
    required = windows * args.blocks * BLOCK * 4
    if required > shutil.disk_usage(args.output).free:
        raise OSError(f"Need {required / 2**20:.1f} MiB for the Pluto recordings")
    mask = None
    if keyed:
        trials, mask = key_schedule(args.offsets_hz, args.key_pairs, args.seed, args.message.encode())
    else:
        trials = [args.offsets_hz[t % 3:] + args.offsets_hz[:t % 3] for t in range(args.trials)]
    setups, commands = [], []
    origin = time.monotonic()
    with pluto(args.pluto, center, args.gain_db) as (snap, actual_center, actual_rate):
        for trial, keys in enumerate(trials):
            print(f"Trial {trial + 1}: pre", flush=True)
            snap(args.output / f"pre{trial}.ci16", args.blocks, keyed=keyed)
            with tuner(args) as (setup, tune):
                setups.append(setup)
                for step, offset in enumerate(keys):
                    requested = args.frequency_hz + offset - IF_HZ
                    info = tune(requested)
                    label = "Control only" if args.closed_control else f"RTL center {requested} Hz"
                    print(f"{label}, nominal LO offset {offset:+d} Hz", flush=True)
                    time.sleep(.075 if keyed else .25)
                    before = time.monotonic() - origin
                    snap(args.output / f"on{trial}-{step}.ci16", args.blocks, keyed=keyed)
                    commands.append(dict(info, start_seconds=before, end_seconds=time.monotonic() - origin))
            print("RTL closed, post", flush=True)
            time.sleep(.2)
            snap(args.output / f"post{trial}.ci16", args.blocks, keyed=keyed)
    meta = dict(center_hz=actual_center, frequency_hz=args.frequency_hz, trials=trials,
                observe_harmonic=args.observe_harmonic,
                sample_rate_hz=actual_rate, if_hz=IF_HZ, serial=args.serial,
                key_pairs=args.key_pairs, seed=args.seed, setups=setups, commands=commands, drive=args.drive,
                closed_control=args.closed_control,
                message_mask=mask,
                blocks=args.blocks, gain_db=args.gain_db, no_dither=args.no_dither)
    (args.output / "manifest.json").write_text(json.dumps(meta, indent=2) + "\n")


def nominal_lo(hz, clock=28_800_000):
    # R82xx chooses the divider from rounded kHz, then rounds the
    # fractional-N word in Hz. At 325 MHz a step is about 109.86 Hz.
    khz = (hz + 500) // 1000
    divider = 2
    while khz * divider < 1_770_000 and divider < 64:
        divider *= 2
    word = (clock + hz * divider * 65_536) // (2 * clock)
    return word * 2 * clock / (divider * 65_536)


def analyze(directory, harmonic=None):
    meta = json.loads((directory / "manifest.json").read_text())
    if harmonic is not None:
        if meta.setdefault("observe_harmonic", harmonic) != harmonic:
            raise ValueError("Requested harmonic differs from capture metadata")
    if meta.get("key_pairs"):
        return tracking.analyze_pairs(directory, meta)
    fundamental = meta["frequency_hz"]
    harmonic = meta.get("observe_harmonic", 1)
    rf = fundamental * harmonic
    keys = sorted(meta["trials"][0])
    if (len(meta["trials"]) < 2 or len(set(keys)) != 3 or
            any(sorted(t) != keys for t in meta["trials"])):
        raise ValueError("Need repeated trials with the same three distinct keys")
    size = 8 * BLOCK
    spacing = meta["sample_rate_hz"] / size
    center = meta["center_hz"] - rf
    expected = np.array([nominal_lo(fundamental + k) * harmonic - rf for k in keys])
    limit = 12000  # common clock error, Hz
    bins = np.arange(int((min(expected) - center - limit) / spacing) - 8,
                     int((max(expected) - center + limit) / spacing) + 9)
    frequencies = center + bins * spacing
    if max(abs(bins)) >= size // 2:
        raise ValueError("Requested offsets outside recorded bandwidth")
    window = np.hanning(size)

    def spectrum(name):
        samples = tracking.read_iq(directory, name, meta["blocks"] * BLOCK)
        power = np.zeros(len(bins))
        for start in range(0, len(samples) - size + 1, size // 2):
            power += abs(np.fft.fft(samples[start:start + size] * window)[bins]) ** 2
        # Sum three bins so half-bin offsets are not penalized.
        return np.convolve(power, np.ones(3), mode="same")

    on, pre, post = [], [], []
    for trial, order in enumerate(meta["trials"]):
        pre.append(spectrum(f"pre{trial}"))
        post.append(spectrum(f"post{trial}"))
        on.append([spectrum(f"on{trial}-{order.index(k)}") for k in keys])
    on = np.array(on)
    pre, post = np.array(pre), np.array(post)
    floor = np.median(on, axis=2, keepdims=True)
    # Require a repeatable excess against both closed controls, the other
    # two commanded frequencies at this exact RF bin and the local floor.
    wrong = np.maximum(np.roll(on, 1, axis=1), np.roll(on, -1, axis=1))
    controls = np.maximum(pre, post)[:, None]
    background = np.maximum(np.maximum(controls, wrong), floor)

    def db(value, reference):
        return 10 * np.log10(np.maximum(1e-15, value) / np.maximum(1e-15, reference))

    contrasts = db(on, background)
    errors = np.arange(-limit, limit + 1, spacing)
    ix = np.rint((expected[:, None] + errors - frequencies[0]) / spacing).astype(int)
    # A pass requires all three offsets in a strict majority of trials.
    scores = contrasts[:, np.arange(3)[:, None], ix].min(axis=1)
    consensus = np.sort(scores, axis=0)[(len(on) - 1) // 2]
    best = int(np.argmax(consensus))
    verified = bool(consensus[best] >= 6.0)
    print(f"{'TRACKED' if verified else 'UNVERIFIED'} at harmonic {harmonic}: best common clock offset "
          f"{errors[best]:+.0f} Hz, weakest key {consensus[best]:+.1f} dB (need +6 dB)")
    for i, key in enumerate(keys):
        j = ix[i, best]
        values = ", ".join(f"{d:+.1f}" for d in contrasts[:, i, j])
        print(f"  command {key:+d} Hz, candidate {frequencies[j]:+.0f} Hz, "
              f"contrast by trial [{values}] dB")
    fixed = db(on.mean(axis=0), np.maximum(controls, floor).mean(axis=0)).min(axis=0)
    j = int(np.argmax(fixed))
    print(f"Strongest common line {frequencies[j]:+.0f} Hz, "
          f"{fixed[j]:+.1f} dB across keys vs closed/floor (excluded as LO evidence)")
    return verified


def keyed_self_test():
    from unittest import TestCase

    check = TestCase()
    check.assertEqual(nominal_lo(324_997_100), 324_997_119.140625)
    check.assertEqual(nominal_lo(325_003_700), 325_003_710.9375)
    check.assertEqual(nominal_lo(325_000_000, 26_000_000), 325_000_000)
    for value in (None, c.c_void_p(-1).value, c.c_void_p(-4095).value):
        check.assertRaises(RuntimeError, checked_pointer, value, "test")
    check.assertEqual(checked_pointer(65536, "test"), 65536)
    check.assertEqual(tracking.probability(np.ones(16)), 1 / 65536)
    check.assertEqual(tracking.probability(np.zeros(16)), 1)
    check.assertEqual(tracking.probability(np.array([1, -1, 1])), .5)
    rng = np.random.default_rng(1701)
    message = b"OK"
    trials, mask = key_schedule([-2900, 3700], 32, 731, message)
    rf, center = 325_000_000, 1_300_250_000
    model = {-2900: -2881, 3700: 3711}
    commands = []
    t = np.arange(BLOCK) / RATE
    with TemporaryDirectory() as temp:
        folder = Path(temp)
        fixed = 180 * np.exp(2j * np.pi * (rf * 4 - center - 7446) * t)

        def save(name, signal):
            samples = rng.normal(0, 100, (BLOCK, 2))
            samples += np.column_stack((signal.real, signal.imag))
            samples.astype("<i2").tofile(folder / (name + ".ci16"))

        for trial, keys in enumerate(trials):
            save(f"pre{trial}", fixed)
            save(f"post{trial}", fixed)
            for step, key in enumerate(keys):
                clock = len(commands)
                commands.append(dict(start_seconds=clock, end_seconds=clock + 0.5,
                                     center_hz=rf + key - IF_HZ, predicted_lo_hz=rf + model[key]))
                hz = 4 * (rf + model[key]) - center + 2608 + (clock - 32)
                save(f"on{trial}-{step}", fixed + 12 * np.exp(2j * np.pi * hz * t))
        meta = dict(frequency_hz=rf, center_hz=center, sample_rate_hz=RATE, blocks=1,
                    trials=trials, commands=commands, key_pairs=32, observe_harmonic=4,
                    message_mask=mask, if_hz=IF_HZ)
        powers, labels, times, spacing = tracking.spectra(folder, meta)
        result = tracking.decode(powers, labels, times, spacing)
        check.assertTrue(result["tracked"])
        check.assertEqual(result["correct"], 16)
        check.assertEqual(tracking.payload(result["decoded"], mask), message)
        check.assertLess(abs(result["cfo_hz"] - 2608), 100)
        # Relabel only the held-out pairs. The same bits must decode,
        # but the independent check must fail.
        shuffled = labels.copy()
        shuffled.reshape(-1, 8)[:, 4:] *= -1
        wrong = tracking.decode(powers, shuffled, times, spacing)
        np.testing.assert_array_equal(wrong["decoded"], result["decoded"])
        check.assertFalse(wrong["tracked"])
        fixed_only = np.broadcast_to(powers[:, :1], powers.shape)
        check.assertFalse(tracking.decode(fixed_only, labels, times, spacing)["tracked"])
        check.assertRaises(ValueError, tracking.spectra, folder, dict(meta, commands=commands[:-1]))
        np.array([2047, 0], dtype="<i2").tofile(folder / "bad.ci16")
        check.assertRaisesRegex(ValueError, "Clipped", tracking.read_iq, folder, "bad", 1)
        check.assertRaisesRegex(ValueError, "Incomplete", tracking.read_iq, folder, "bad", 2)
    print("PASS: keyed fourth harmonic, independent message, held-out reversal, fixed and invalid controls")


def self_test():
    import rtl_lo_monitor
    driver.self_test()
    keyed_self_test()
    rtl_lo_monitor.self_test(nominal_lo, BLOCK)
    rng = np.random.default_rng(777)
    rf, center = 325_000_000, 325_250_000
    keys = [-2900, 0, 3700]
    # Independent expected divider results, rounded to the nearest Hz.
    synthesized = {-2900: -2881, 0: -24, 3700: 3711}
    trials = [keys, keys[1:] + keys[:1]]
    t = np.arange(8 * BLOCK) / RATE

    def tone(hz):
        return np.exp(2j * np.pi * (hz + rf - center) * t)

    with TemporaryDirectory() as temp:
        folder = Path(temp)
        manifest = dict(frequency_hz=rf, center_hz=center, sample_rate_hz=RATE,
                        blocks=8, trials=trials)
        (folder / "manifest.json").write_text(json.dumps(manifest))

        def save(name, signal=0):
            noise = rng.normal(0, 120, (len(t), 2))
            data = noise + np.column_stack(np.broadcast_arrays(np.real(signal), np.imag(signal)))
            data.astype("<i2").tofile(folder / (name + ".ci16"))

        for trial in range(len(trials)):
            save(f"pre{trial}")
            save(f"post{trial}")
        fixed = 40 * tone(-7446)
        for direction in (0, -1, 1):
            print({0: "Fixed only", -1: "Mirror", 1: "Tracking"}[direction])
            for trial, order in enumerate(trials):
                for step, key in enumerate(order):
                    carrier = fixed + 7 * tone(553 + direction * synthesized[key])
                    save(f"on{trial}-{step}", carrier)
            if analyze(folder) != (direction == 1):
                raise RuntimeError("Unexpected synthetic classification")
    print("PASS: fixed, mirror and tracking fixtures")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serial")
    parser.add_argument("--pluto", default="usb:")
    parser.add_argument("--frequency-hz", type=int)
    parser.add_argument("--offsets-hz", nargs="+", type=int,
                        help="three LO offsets, or two for --key-pairs")
    parser.add_argument("--key-pairs", type=int,
                        help="randomized low/high pairs instead of three-key trials (32+ in groups of 8)")
    parser.add_argument("--closed-control", action="store_true",
                        help="record a negative control with Pluto alone, using --key-pairs")
    parser.add_argument("--seed", type=int, default=731, help="key-pair shuffle seed")
    parser.add_argument("--message", default="", help="send UTF-8 test bytes in randomized held-out pairs "
                        "(16 pairs per byte, 32 minimum)")
    parser.add_argument("--drive", choices=driver.MODES, default="default")
    parser.add_argument("--pluto-offset-hz", type=int, default=250000)
    parser.add_argument("--observe-harmonic", type=int, metavar="N",
                        help="listen with Pluto at N times the LO frequency (default 1). "
                        "Also selects N for recordings made without harmonic metadata.")
    parser.add_argument("--gain-db", type=int, default=66)
    parser.add_argument("--no-dither", action="store_true", help="disable R820T PLL dithering before tuning")
    parser.add_argument("--trials", type=int, default=3)
    parser.add_argument("--blocks", type=int, help="32 blocks/s (default 16 for paired runs, otherwise 24)")
    parser.add_argument("--output", type=Path)
    timing = parser.add_mutually_exclusive_group()
    timing.add_argument("--symbol-seconds", type=float, default=.25,
                        help="monitor slot duration in seconds (default 0.25)")
    timing.add_argument("--symbol-rate", type=int, help="monitor symbol rate in Hz (2–256)")
    parser.add_argument("--tones", type=int, choices=(2, 4, 8), default=2,
                        help="FSK tone count for the Pluto frame monitor (default 2)")
    parser.add_argument("--calibration", action="store_true",
                        help="look for the three calibration positions instead of framed data")
    parser.add_argument("--capture-only", action="store_true")
    offline = parser.add_mutually_exclusive_group()
    offline.add_argument("--analyze", type=Path)
    offline.add_argument("--monitor-seconds", type=float,
                         help="monitor continuously on Pluto alone and save compact spectra (.npz)")
    offline.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
        return
    if args.observe_harmonic is not None and args.observe_harmonic < 1:
        parser.error("--observe-harmonic must be positive")
    if args.tones != 2 and (args.monitor_seconds is None or args.calibration):
        parser.error("--tones 4 or 8 requires frame monitoring")
    if args.analyze:
        if args.analyze.suffix == ".npz":
            import rtl_lo_monitor
            return 0 if rtl_lo_monitor.analyze(args.analyze) else 1
        return 0 if analyze(args.analyze, args.observe_harmonic) else 1
    args.observe_harmonic = args.observe_harmonic or 1
    # Unwind the IIO and RTL contexts on shell termination as on Ctrl-C.
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, signal.default_int_handler)
    if args.monitor_seconds is not None:
        import rtl_lo_monitor
        if not args.frequency_hz or args.frequency_hz < 1 or not args.output or args.output.suffix != ".npz":
            parser.error("monitor needs --frequency-hz and --output PATH.npz")
        if args.serial or args.no_dither or args.drive != "default" or args.message or args.closed_control \
                or args.offsets_hz or args.key_pairs:
            parser.error("monitor uses Pluto alone and has no RTL or message settings")
        if args.symbol_rate is not None:
            if not 2 <= args.symbol_rate <= 256:
                parser.error("use a symbol rate of 2–256 Hz")
            args.symbol_seconds = 1 / args.symbol_rate
        if not 4 <= args.monitor_seconds <= 300 or not 1 / 256 <= args.symbol_seconds <= .5:
            parser.error("monitor for 4–300 seconds using 0.00390625–0.5 second slots")
        if not 50_000 <= abs(args.pluto_offset_hz) <= 700_000:
            parser.error("place the monitored signal 50–700 kHz from Pluto DC")
        rtl_lo_monitor.capture(args, pluto, nominal_lo, BLOCK)
        if args.capture_only:
            return
        return 0 if rtl_lo_monitor.analyze(args.output) else 1
    if args.message:
        required = max(32, 16 * len(args.message.encode()))
        if args.key_pairs is None:
            args.key_pairs = required
        if args.key_pairs < required:
            parser.error(f"use at least {required} pairs for this UTF-8 message")
    if args.closed_control and (not args.key_pairs or args.no_dither or args.drive != "default"):
        parser.error("--closed-control requires --key-pairs and no RTL settings")
    if not args.frequency_hz or not args.output or not (args.serial or args.closed_control):
        parser.error("capture requires --serial, --frequency-hz and --output")
    if args.key_pairs is not None and (args.key_pairs < 32 or args.key_pairs % 8 or args.seed < 0):
        parser.error("use at least 32 randomized pairs in groups of 8 and a nonnegative seed")
    if args.blocks is None:
        args.blocks = 16 if args.key_pairs else 24
    if args.offsets_hz is None:
        args.offsets_hz = [-2900, 3700] if args.key_pairs else [-2900, 0, 3700]
    if len(args.offsets_hz) != (2 if args.key_pairs else 3):
        parser.error("use two offsets for randomized pairs or three for a standard trial")
    if args.trials < 2 or args.blocks < 8 or args.blocks % 4:
        parser.error("use at least two trials and a multiple of 4 blocks (at least 8)")
    if min(np.diff(sorted(args.offsets_hz))) < 1000:
        parser.error("separate the keys by at least 1000 Hz")
    if not all(0 < args.frequency_hz + k - IF_HZ < 2**32 for k in args.offsets_hz):
        parser.error("RTL center frequencies must fit unsigned 32-bit Hz")
    if any(not 30000 <= abs(k * args.observe_harmonic - args.pluto_offset_hz) <= 700000
           for k in args.offsets_hz):
        parser.error("place each key 30–700 kHz from Pluto DC")
    capture(args)
    if not args.capture_only:
        return 0 if analyze(args.output) else 1


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        print("Probe interrupted", file=sys.stderr)
        raise SystemExit(130)
    except (ValueError, OSError, RuntimeError, KeyError, TypeError, EOFError, BadZipFile) as error:
        print(f"Probe failed: {error}", file=sys.stderr)
        raise SystemExit(2)
