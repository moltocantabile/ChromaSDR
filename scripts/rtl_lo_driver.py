"""R820T tuning diagnostics for rtl-lo-check. The caller owns the open device."""

import ctypes as c


IF_HZ = 3_570_000
# R82xx gain indices. Mixer index 15 is 0.8 dB below index 14.
_STAGES = {"quiet": (0, 0), "mix": (0, 14), "lna": (15, 0), "both": (15, 14)}
MODES = ["default", *_STAGES]


def _xtal(rtl, dev):
    clock = c.c_uint32()
    if rtl.rtlsdr_get_xtal_freq(dev, None, c.byref(clock)) or not clock.value:
        raise RuntimeError("Cannot read configured RTL tuner clock")
    return clock.value


def setup(rtl, dev, mode):
    """Call immediately after open, before changing sample rate or IF."""
    if mode not in MODES:
        raise ValueError(f"Unknown R820T gain mode {mode}")
    if rtl.rtlsdr_get_tuner_type(dev) != 5:
        raise RuntimeError("This probe requires an R820T/2 tuner")
    clock = _xtal(rtl, dev)
    if mode != "default":
        gain = getattr(rtl, "rtlsdr_set_tuner_gain_ext", None)
        if not gain:
            raise RuntimeError("This driver lacks independent LNA and mixer gain control")
        if rtl.rtlsdr_set_tuner_gain_mode(dev, 1) or gain(dev, *_STAGES[mode], 0):
            raise RuntimeError("Cannot configure R820T gain stages")
    return dict(mode=mode, tuner_xtal_hz=clock)


def _pll(regs, clock):
    # In librtlsdr 0.9git, 0..4 are live I²C status. The remaining
    # bytes are the driver's register cache, not independent RF readback.
    if not regs[2] & 0x40:
        raise RuntimeError("Live tuner status indicates no PLL lock")
    reference = clock / (2 if regs[0x10] & 0x10 else 1)
    divider = 2 << (regs[0x10] >> 5)
    nint = 13 + 4 * (regs[0x14] & 63) + (regs[0x14] >> 6)
    sdm = 0 if regs[0x12] & 8 else (regs[0x16] << 8) | regs[0x15]
    step = 2 * reference / (divider * 65536)
    return dict(cached_pll_hz=step * (nint * 65536 + sdm), step_hz=step,
                divider=divider, sideband=regs[7] >> 7, dither=not bool(regs[0x12] & 16),
                lna_index=regs[5] & 15 if regs[5] & 16 else None,
                mixer_index=None if regs[7] & 16 else regs[7] & 15)


def tune(rtl, dev, requested_hz):
    """Set RTL center in Hz and check the nominal high-side LO configuration."""
    if not 0 < requested_hz < 2**32:
        raise ValueError("RTL tuning frequency out of range")
    if rtl.rtlsdr_set_center_freq(dev, c.c_uint32(requested_hz)):
        raise RuntimeError("RTL tuning failed")
    rtl.rtlsdr_get_center_freq.restype = c.c_uint32
    if rtl.rtlsdr_get_center_freq(dev) != requested_hz:
        raise RuntimeError("RTL center readback mismatch")
    lock = getattr(rtl, "rtlsdr_is_tuner_PLL_locked", None)
    if lock and lock(dev):
        raise RuntimeError("RTL PLL not locked")
    target = requested_hz + IF_HZ
    state = dict(center_hz=requested_hz, lock=True if lock else None,
                 predicted_lo_hz=target, cached_pll_hz=None)
    # Require the extended-driver ABI before calling its register-array API.
    read = getattr(rtl, "rtlsdr_get_tuner_i2c_register", None)
    if lock and read and hasattr(rtl, "rtlsdr_set_tuner_gain_ext"):
        regs = (c.c_uint8 * 32)()
        if read(dev, regs, len(regs)):
            raise RuntimeError("Cannot read R820T PLL status")
        state.update(_pll(regs, _xtal(rtl, dev)))
        actual = state["cached_pll_hz"]
        if state["sideband"] or abs(actual - target) > state["step_hz"] / 2 + 1:
            raise RuntimeError(f"Expected LO {target} Hz but driver PLL cache gives {actual:.2f} Hz")
        state["predicted_lo_hz"] = actual
    return state


def self_test():
    from unittest import TestCase
    from unittest.mock import Mock

    check = TestCase()
    rtl, dev = Mock(), object()
    regs = bytearray(32)
    regs[2] = 0x40
    regs[0x10], regs[0x12], regs[0x14:0x17] = 0x40, 0x10, bytes([8, 0x8e, 0x23])

    def read(_, dest, count):
        dest[:] = regs
        return 0

    def xtal(_, __, dest):
        c.cast(dest, c.POINTER(c.c_uint32))[0] = 28_800_000
        return 0

    rtl.rtlsdr_get_xtal_freq.side_effect = xtal
    rtl.rtlsdr_get_tuner_type.return_value = 5
    rtl.rtlsdr_get_tuner_i2c_register.side_effect = read
    rtl.rtlsdr_get_center_freq.return_value = 321_430_000
    rtl.rtlsdr_set_center_freq.return_value = rtl.rtlsdr_is_tuner_PLL_locked.return_value = 0
    rtl.rtlsdr_set_tuner_gain_mode.return_value = rtl.rtlsdr_set_tuner_gain_ext.return_value = 0
    setup(rtl, dev, "default")
    rtl.rtlsdr_set_tuner_gain_mode.assert_not_called()
    setup(rtl, dev, "mix")
    rtl.rtlsdr_set_tuner_gain_ext.assert_called_once_with(dev, 0, 14, 0)
    result = tune(rtl, dev, 321_430_000)
    check.assertEqual(result["cached_pll_hz"], 324_999_975.5859375)
    check.assertFalse(result["dither"])
    regs[0x15] = 0x8f
    with check.assertRaisesRegex(RuntimeError, "Expected LO"):
        tune(rtl, dev, 321_430_000)
    regs[2] = 0
    with check.assertRaisesRegex(RuntimeError, "no PLL lock"):
        tune(rtl, dev, 321_430_000)
    del rtl.rtlsdr_get_tuner_i2c_register
    check.assertIsNone(tune(rtl, dev, 321_430_000)["cached_pll_hz"])
    rtl.rtlsdr_get_tuner_type.return_value = 6
    with check.assertRaisesRegex(RuntimeError, "R820T"):
        setup(rtl, dev, "default")
    print("PASS: R820T profile, divider, fallback and lock checks")
