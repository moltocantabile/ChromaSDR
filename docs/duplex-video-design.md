# Transmitter and SDR video design

## Duplex boundary

A Receiver pane can operate alongside a [Transmitter pane](duplex-ui.md) on a different radio. A Pluto transmitter also has a local RX monitor through the same libiio context. The receiver supports live and recorded Robot 36 images and PNG export.

Continuous transmission feeds a single device session until Stop or source completion. Burst mode sends the selected finite waveform once. The Pluto backend checks the hardware, the current configuration, the actual samples and the selected connection profile. The separate CLI preflight checks setup without sending. The app does not require a preflight command or a token.

- Use one leased context per URI. Keep RX and TX sample rates equal. LO, bandwidth and gain are independent.
- Use the [cable and antenna limits](duplex-ui.md) that match the physical connection. The initial gain is −89.75 dB. Software dBFS alone cannot determine radiated power.
- Encode TX I/Q as signed 16-bit left-justified 12-bit samples. Use a bounded non-cyclic buffer, keep the sample source state across refills and prevent concurrent sends.
- Use the selected Transmitter pane for [scripted sends](scripting.md#send-a-sequence). The receiver device interface and network control remain separate.

Stop, cancellation, RX/TX error, disconnect, watchdog expiry and app termination all use the same idempotent shutdown. Stop new samples, drain queued blocks within the deadline or cancel blocked I/O, release buffers, disable DDS outputs, apply maximum attenuation and close the context. Report incomplete shutdown to the operator. Non-cyclic buffers limit the queued samples when the host stops supplying new data. Hardware failures can still prevent verification.

References:

- [ADALM-PLUTO hardware](https://www.analog.com/en/resources/evaluation-hardware-and-software/evaluation-boards-kits/ADALM-PLUTO.html)
- [AD9361 IIO driver](https://wiki.analog.com/resources/tools-software/linux-drivers/iio-transceiver/ad9361)
- [libiio buffer API](https://analogdevicesinc.github.io/libiio/main/api/c/buffer/)
- [libiio migration guide](https://analogdevicesinc.github.io/libiio/main/migration/)
- [ADI Pluto sample-format mapping](https://ez.analog.com/adiacademy/university-program/f/q-a/570806/mapping-from-integers-to-buffer-values-for-pluto-in-tx-and-rx)

## First Video Decoder: Robot 36 SSTV

The first credible SDR video decoder is Robot 36 color SSTV: a 320×240 still image received over approximately 36 seconds. It is not live motion video. The pipeline is:

```text
IQ player or SDR device
        │
        ▼
FM data demodulator ── 48 kHz audio
        │
        ▼
SSTV decoder ── VIS, sync, 240 scan lines
        │
        ▼
SSTV frame + progress snapshots
```

The centered FM path resamples to 48 kHz and skips audible de-emphasis. The decoder checks sync, VIS parity and [Robot 36 line timing](https://sstv.org.uk/docs/modes/detail/robot-r36/), then converts luma and alternating chroma to RGB. The [VIS code](https://ronutz.com/en/garage/sstv/) arrives least-significant bit first. A 1,100 Hz tone encodes one and 1,300 Hz encodes zero.

Robot 36 is practical because its Apache-2.0 reference implementation uses straightforward complex mixers, filters, discriminators, and sync detection:

- [Robot 36 decoder](https://github.com/xdsopl/robot36/blob/android/app/src/main/rs/decoder.rs)
- [Mode timings](https://github.com/xdsopl/robot36/blob/android/app/src/main/rs/modes.rsh)
- [License](https://github.com/xdsopl/robot36/blob/android/app/src/main/LICENSE)

## IQ Playback

The player uses a pull-based IQSource, validates metadata and file size, seeks by complex sample, supports pause/cancel/rate and processes bounded chunks. A complete sequential read verifies the optional SHA-256 digest. Do not use `bufferingNewest` for offline decoding because dropped samples corrupt timing. Do not use the current whole-file `IQRecorder.load` for long captures; a 36-second 2.097 MS/s SSTV recording is roughly 576 MiB.

## Tests

- Duplex: state transitions, concurrent-send rejection, range/NaN rejection, clipping rejection, idempotent stop, injected-error TX-off, kill-switch call ordering, finite bursts, and proof that RTL-SDR/scripting expose no TX path.
- Video: VIS parity, tone frequencies, chunk-boundary continuity, missing/extra sync, clock drift, color-bar golden frame, incomplete-frame rejection, seek/EOF/corrupt metadata, bounded memory, and faster-than-real-time fixture decoding.

## Deferred

- Cyclic playback, DDS tone API, automatic calibration, remote TX, MIMO and sample-exact TDD.
- Other SSTV modes, live NTSC/PAL/SECAM, DVB-T/ATSC/DRM, transport/codec decoding, and SSTV transmission.
