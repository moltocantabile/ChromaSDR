# Receiver Benchmark: ChromaSDR, SDRSharp, Gqrx and specialized receivers

ChromaSDR status updated 2026-12-19. The comparison covers workflows and capabilities. See the [validation log](validation.md) for RF measurements.

## Reference baselines

- **SDRSharp** is the primary workflow reference. The [Big Book 2024](https://airspy.com/downloads/SDRsharp_Big_Book_2024.pdf) documents its source, radio, audio/AGC, FFT, recording, frequency-management, SpyServer, slice, WFM stereo, and RDS workflows. The [RTL-SDR SDRSharp guide](https://www.rtl-sdr.com/sdrsharp-users-guide/) supplies the user-facing baseline for tuning, modes, IQ correction, audio filtering, AGC, noise blanking, FFT controls, and recording.
- **Gqrx 2.17.7** is the cross-platform receiver reference. Its [2.17.7 README](https://github.com/gqrx-sdr/gqrx/blob/v2.17.7/README.md) describes automatic device discovery, AM/FM/SSB or FFT-only operation, saved sessions, and network hooks. The [2.17.7 release](https://github.com/gqrx-sdr/gqrx/releases/tag/v2.17.7) adds remote I/Q-recording control, multiple remote-control connections, an ARM Mac DMG fix, and an MSVC fix. The cumulative [2.17 release notes](https://github.com/gqrx-sdr/gqrx/releases/tag/v2.17) document Avg/Fill/Histogram plot modes, min hold, and selectable scaling; [2.17.1](https://github.com/gqrx-sdr/gqrx/releases/tag/v2.17.1) added SigMF recording.

## Existing parity and gaps

| Area | Reference baseline | ChromaSDR today | Assessment |
|---|---|---|---|
| Core receive loop | Device setup, spectrum/waterfall, tuning, modes, gain, squelch, audio | RTL-SDR, Pluto, SoapySDR, rtl_tcp and SpyServer sources, Metal spectrum/waterfall, click tuning, FM/WFM/AM/DSB/SAM/USB/LSB/CW, squelch and audio | Essential single-receiver workflow is covered. |
| Demodulation | SDRSharp documents WFM stereo/RDS and synchronous-AM-oriented controls. Gqrx covers AM/FM/SSB and FFT-only use | Stereo WFM with native RDS, envelope AM, carrier-tracking SAM and NFM CTCSS/DCS | [Recorded broadcasts](wfm-stereo-rds-design.md#recorded-broadcast-results) verified station selection, IDs, service names and RadioText. |
| Spectrum controls | SDRSharp exposes FFT windows and smoothing; Gqrx 2.17 adds detector/render modes and scaling | FFT size/window, EMA, average/peak/min detectors, pan/zoom, dB range, waterfall controls, bookmark markers, and reference overlay | Core controls and navigation are exposed; calibration/export remain follow-ups. |
| Audio processing | SDRSharp exposes audio filtering, AGC, multiple noise blankers, and noise reduction | High/low/notch filters, RMS AGC, one I/Q impulse blanker and optional spectral noise reduction | Deterministic tests cover the DSP. Field calibration and multi-stage blanking remain open. |
| IQ correction | SDRSharp has Correct IQ and Swap I/Q; Gqrx exposes frequency and I/Q-balance corrections | Swap, spectral inversion, Q amplitude/phase correction, and DC blocking with native controls | Capability is exposed; assisted calibration and persistence remain follow-ups. |
| Capture and exchange | SDRSharp records baseband and audio WAV. Gqrx supports I/Q, WAV and SigMF. | Native `.iq`, SigMF, stereo WAV-IQ, audio WAV, clips and I/Q playback with optional audio | [Independent file tests](interchange-validation.md) cover three SigMF types and two WAV encodings. The player also opens SDRangel WAV-IQ with embedded metadata and [decodes satellite packets](validation.md#recorded-packets-in-the-app). |
| Remote and multi-channel | SDRSharp supports SpyServer and slices. Gqrx supports sessions and network control. | Explicit network and plugin sources, multiple panes with paired Pluto RX and TX, two VFOs per independent receiver | [Hamlib](receiver-workspace.md#hamlib-control) controls the selected VFO. The [Control API](control-api.md) also controls receiver tuning and recording. Both bind to loopback. |
| Frequency management | SDRSharp combines a frequency database, groups, spectrum display, and scanning; Gqrx provides bookmarks | Unit-aware tuning, persistent bookmarks, adaptive scanning, Activity Atlas, and grouped Frequency Manager with JSON import/export | Scan a saved group or regional list, hold on activity and skip individual channels. There is no time scheduler. |

## Specialized receivers

The comparisons below cover the workflows a user can complete in the app. The [test log](validation.md#traffic-reception) distinguishes captured signals from local reception.

| Reference workflow | Where to use it in ChromaSDR | Limits |
|---|---|---|
| [RTL1090 aircraft decoding](https://www.rtl-sdr.com/a-detailed-guide-to-setting-up-rtl1090-for-ads-b-decoding/) and [SDRangel aircraft tracking](https://github.com/f4exb/sdrangel/blob/master/plugins/channelrx/demodadsb/readme.md) | **Decoders → ADS-B → Tune & Start** selects 1090 MHz. DF17 and supported DF18 reports populate aircraft lists, CSV and plots. Includes Gillham altitude, paired surface CPR with reference coordinates and a Beast TCP feed. | Surface ambiguity needs a nearby reference. No uplink. |
| [dump978](https://github.com/mutability/dump978) | **Decoders → UAT · 978 MHz** or file playback. Demodulates basic and long aircraft downlinks with Reed–Solomon error correction. | Aircraft downlink only. Test material consists of recorded payloads remodulated into noisy I/Q. |
| [RTLSDR-Airband scanning](https://github.com/rtl-airband/RTLSDR-Airband/wiki/Configuring-channels-for-scan-mode) and [parallel channels](https://github.com/rtl-airband/RTLSDR-Airband/wiki/Configuring-channels-for-multichannel-mode) | **VHF airband** tunes 25 or 8.33 kHz AM channel labels and sweeps 118–137 MHz. **Channels** cycles through saved groups. Two VFOs share a receiver span. | One selected speaker source across the workspace. A swept band can miss short calls. |
| [SDRangel AIS](https://github.com/f4exb/sdrangel/blob/master/plugins/channelrx/demodais/readme.md) | **Decoders → AIS → Tune & Start** selects 162 MHz and monitors 161.975 and 162.025 MHz simultaneously. CRC-verified reports update MMSI, vessel details, motion and positions. | AIS types 1–3, 5, 18, 19 and 24. Optional MapKit view and AIVDM UDP output. No nautical chart layers. |
| [SDRangel frequency scanner](https://github.com/f4exb/sdrangel/blob/master/plugins/channelrx/freqscanner/readme.md) and [SDR#](https://airspy.com/downloads/SDRsharp_Big_Book_v4.0.pdf) | [Channel groups](receiver-workspace.md#scan-a-group) include FM, marine voice and weather. Users can enter custom frequency ranges and schedule a one-time scan. Dwell starts on a fresh spectrum. Use Next, Skip or hold above the measured floor. | Sequential retunes. For simultaneous listening use independent receivers or in-span VFOs. |
| [SoapySDR device API](https://github.com/pothosware/SoapySDR/blob/master/include/SoapySDR/Device.hpp) | **Connect Radio…** uses the selected plugin, channel and port for RX or TX. Dedicated TX-only devices can advertise their own capabilities. | Requires a matching 0.8 module. [Hardware checks](validation.md#plugin-radio-and-speaker-checks) include RTL RX and Pluto RX and TX. Shared duplex uses native Pluto. |
| [SDR Console satellite tracking](https://www.sdr-radio.com/tracking) | [Satellite tracking](receiver-workspace.md#satellite-tracking) predicts passes from local TLE data and applies receive Doppler correction to the selected audio VFO. | One orbit per pane, geometric horizon. No rotator control. |

In both traffic lists, the scope icon beside **Copy CSV** opens a north-up plot with nautical-mile range rings. Select a contact for coordinates and age. The center is computed from visible positions, so distances are relative to that center. The plot requires no map server or location permission. Aircraft positions expire after 30 seconds and vessel positions after 180 seconds of input time.

## Current implementation round

The current round adds device-neutral Core controls, deterministic tests, and native pane controls. `ReceiverProcessor` and `ReceiverSession` apply the audio, IQ, and spectrum configurations; corrected buffers feed the FFT, demodulator, video, and clip paths. Raw `IQCapture` still records the original stream. The Sensing panel presents the signal-statistics report.

- **Signal statistics:** normalized spectral entropy, spectral flatness, spectral crest factor, contiguous 99% occupied bandwidth, upper-median noise floor, noise-floor-relative occupancy, and optional I/Q RMS/crest/DC fraction. Grid changes and invalid input reset remembered state explicitly.
- **Audio DSP:** 48 kHz high-pass, low-pass, and fixed-Q notch biquads; RMS AGC with target, attack, release, and ±60 dB gain bounds; and an impulse blanker that replaces an over-threshold complex sample with the last accepted sample without lookahead. The default is exact passthrough, and `Demodulator.process` accepts the configuration optionally.
- **IQ correction:** identity-by-default swap/inversion, Q gain in dB, phase correction, and a 20 Hz DC blocker. State resets on configuration changes, retunes, sample-rate changes, discontinuities, and indexed gaps while preserving stream metadata. The receiver processor applies correction before spectrum, audio, video, and clips; raw I/Q capture is unchanged.
- **Spectrum analyzer:** Hann, Hamming, Blackman, and rectangular windows; exponential averaging with count 1–256; average, peak-hold, and min-hold detectors; ENBW-aware calibration; and history reset on grid/configuration changes.
- **Audio output:** bounded AVAudioEngine scheduling with played-back completion, CoreAudio device selection/fallback, asynchronous WAV writing, direct WAV playback, and a smooth final limiter.
- **Synchronous AM:** carrier PLL with coherent detection, lock hysteresis, envelope fallback, and reset handling.
- **NFM:** deviation/de-emphasis selection, CTCSS/DCS decoding, and optional tone/code squelch.
- **Spectrum interaction:** pan/zoom/range, waterfall controls, bookmark markers, and reference overlay.
- **Frequency Manager:** named lists/groups, notes/tags, bandwidth metadata, search, and bounded JSON import/export.
- **Interchange/remote:** SigMF, stereo WAV-IQ, and SpyServer with a pong-barrier retune path.

## Decision rationale

Use SDRSharp and Gqrx as workflow baselines rather than cloning their plugin surfaces or architectures. Core-first controls keep defaults inert, make DSP behavior testable without hardware, and fit ChromaSDR's serial per-receiver processing model. The product distinction remains activity history, adaptive scanning, spectral sensing, multi-device comparison, and explicitly safe Pluto duplex. Finishing this wiring before adding demodulators avoids multiplying UI, persistence, CPU, and stream-state complexity.

## Justified follow-ups

1. **WFM stereo/RDS** passed an [accelerated two-hour metadata replay](wfm-stereo-rds-design.md#accelerated-replay-with-a-tuning-offset). Compare with an independent receiver on a stronger local signal.
2. **Multi-slice VFO** has independent tuning/filter state, one device owner, one selected audio source and a 3.2 MS/s cap. Extend [two-slice tests on RTL-SDR and Pluto](validation.md#concurrent-reception-and-recording) to longer runs with simultaneous speaker monitoring.
3. **Scan/frequency manager refinements:** scan ranges/scheduling and calibrated real-world DSP fixtures on top of the existing grouped manager.
4. **Bias tee:** implemented with known-model gating, default-off behavior, explicit confirmation, and force-off cleanup. Physical voltage behavior remains unvalidated.

## Validation pointers

- Focused suites cover audio filters/AGC/blanking, IQ correction and stream resets, spectrum windows/averaging/detectors, and signal-statistics formulas; they are registered in the dependency-free test runner.
- Run `swift build`, `swift run ChromaSDRTests` and `swift run -c release ChromaSDRTests`. The [test matrix](testing.md#full-test-matrix) adds UI, recording, external client and hardware checks.
- Exercise the simulator with `swift run ChromaSDRProbe --device simulator --frequency 100000000 --rate 2048000`.
- Smoke-test every control in live receive and playback, confirm identity defaults and retune/grid resets, verify pane isolation, and check that raw capture remains unchanged while processed paths use correction.
- Keep measured hardware results in the validation log. This round includes direct-tone, simulator receive→demod→output, and release RTL-SDR receive→audio probes with zero IQ/audio drops.
