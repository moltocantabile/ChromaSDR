# SDR Reference Research

This audit informs the roadmap; it is not a claim of completed feature parity.

## Reference Workflows

- SDRSharp's core loop is device configuration, spectrum/waterfall, tuning, mode/bandwidth, gain, audio, scanning, frequency management, and recording. See the [SDRSharp Big Book](https://airspy.com/downloads/SDRsharp_Big_Book_2024.pdf).
- Gqrx emphasizes device discovery, I/O configuration, FFT-only operation, session persistence, and IQ/audio recording. See the [Gqrx README](https://github.com/gqrx-sdr/gqrx#usage).
- CubicSDR demonstrates direct manipulation, keyboard precision, bookmarks, and session-oriented controls. See the [CubicSDR manual](https://github.com/cjcliffe/CubicSDR-Manual/blob/master/application-window.rst).
- SDR++ is a useful reference for keeping a full-featured receiver lightweight and SIMD-oriented. See the [SDR++ README](https://github.com/AlexandreRouma/SDRPlusPlus).

## Design Implications

- Keep one VFO and one demodulator initially; multiple modems should have an explicit CPU budget.
- Separate visual gain, tuner gain, and audio gain.
- Keep spectrum averaging independent from waterfall history.
- Display applied hardware settings, not only requested settings.
- Preserve a spectrum-only/audio-off low-power path.
- Make simulator parity a release requirement.

## Hardware Findings

- RTL-SDR advertises 3.2 MS/s as a theoretical maximum but expects loss above roughly 2.4 MS/s; 2.048 MS/s is a safer default. Query tuner capabilities and persist PPM per device. See [rtl-sdr.h](https://github.com/librtlsdr/librtlsdr/blob/master/include/rtl-sdr.h) and [rtl_test.c](https://github.com/osmocom/rtl-sdr/blob/master/src/rtl_test.c).
- RTL-SDR I/Q is unsigned 8-bit interleaved data. Bias-tee/GPIO state can survive close. Keep the bias tee off by default, require a supported model and explicit confirmation to enable it, and switch it off before closing the device.
- Pluto USB through libiio avoids macOS RNDIS limitations. Sample rate, RF bandwidth, and LO are separate settings; low AD9361 baseband rates may require FIR decimation. See the [AD9361 driver documentation](https://wiki.analog.com/resources/tools-software/linux-drivers/iio-transceiver/ad9361) and [ADI streaming example](https://github.com/analogdevicesinc/libiio/blob/master/examples/ad9361-iiostream.c).
- Pluto profiles differ by AD9363/AD9364/AD9361 and firmware. Query capabilities instead of assuming one range or channel count.
- Local Network privacy can affect network-connected Pluto configurations; USB remains the preferred macOS path. See [Apple TN3179](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy).

## Prioritized Differentiation

1. Persistent, time-indexed activity traces.
2. Adaptive scanning with confidence/persistence.
3. Event-triggered IQ clips with pre-roll and post-roll.
4. Full receiver-state bookmarks and calibration context.
5. Hardware health/setup coach with throughput and PPM diagnostics.
6. Fast two-receiver A/B comparison.
7. Local signal-change alerts and activity digests.
8. Selectable listening-quality/low-power modes.
