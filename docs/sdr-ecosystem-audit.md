# ChromaSDR SDR Ecosystem Audit

This historical snapshot is dated 2026-12-15. See the [current comparison](receiver-benchmark.md#specialized-receivers) for the later aircraft, vessel, airband, scanning and hardware changes.

ChromaSDR baseline: `main` at `676827f`, plus the uncommitted audio, AM, scan-coverage, and test changes present in the working tree when this audit was written. This is a source-level feature/function comparison, not an RF-performance, latency, CPU, or usability parity claim.

## 1. Scope, method, and licensing

### Scope

The comparison covers ChromaSDR and eight receiver ecosystems:

| Short name | Audited baseline | License/source status |
|---|---|---|
| ChromaSDR | Local `676827f` + working-tree changes | No repository `LICENSE*` file was present at audit time; public-distribution licensing remains a release decision. |
| SDR# | Current SDRSharp, assessed from official Airspy SDR# Studio/VDK documentation; last MIT source revision `4e3252b` | Current host is closed-source. The linked historical revision is MIT-licensed; that license does not describe the current host. |
| Gqrx | [v2.17.7](https://github.com/gqrx-sdr/gqrx/tree/v2.17.7) | [GPL-3.0](https://github.com/gqrx-sdr/gqrx/blob/v2.17.7/COPYING). |
| SDR++ | [`cd06c7d`](https://github.com/AlexandreRouma/SDRPlusPlus/tree/cd06c7d) | GPLv3. |
| SDRangel | [`99773b14`](https://github.com/f4exb/sdrangel/tree/99773b14) | [GPL-3.0](https://github.com/f4exb/sdrangel/blob/99773b14/LICENSE). |
| CubicSDR | [`7fc2fbe`](https://github.com/cjcliffe/CubicSDR/tree/7fc2fbe) | [GPL-2.0+](https://github.com/cjcliffe/CubicSDR/blob/7fc2fbe/README.md#license). |
| welle.io | [`0bda40b`](https://github.com/AlbrechtL/welle.io/tree/0bda40b) | [GPL-2.0](https://github.com/AlbrechtL/welle.io/blob/0bda40b/COPYING). |
| Quisk | [`96c7d129`](https://github.com/jimahlstrom/quisk/tree/96c7d129) | GPLv2. |
| OpenWebRX+ | [`7f7a62fc`](https://github.com/luarvique/openwebrx/tree/7f7a62fc) | [AGPL-3.0](https://github.com/luarvique/openwebrx/blob/7f7a62fc/README.md#licensing). |

SDRSharp public workflow references are the [Airspy Big Book 2024](https://airspy.com/downloads/SDRsharp_Big_Book_2024.pdf), the [official Airspy download/documentation page](https://airspy.com/downloads/), and the [last MIT source revision](https://github.com/cgommel/sdrsharp/tree/4e3252bfd77a57cefd7d57c2f7c053d6b0376188) with its [MIT license](https://github.com/cgommel/sdrsharp/blob/4e3252bfd77a57cefd7d57c2f7c053d6b0376188/LICENSE).

### Method and confidence

- ChromaSDR findings were checked against the current source, [handoff](HANDOFF.md), [architecture](architecture.md), and [receiver benchmark](receiver-benchmark.md). Structural discovery used the Tier-2 code graph, followed by exact source reads. Coverage was checked for every relied-on file. The graph predates the dirty tree, so current source is authoritative; partial `ReceiverSession.swift` ranges were read directly.
- External inventories use the audited source findings supplied for this comparison. Each application is linked to its pinned source-of-record above. The current SDRSharp host is the explicit exception: its behavior is documentation-based, with the historical MIT tree used only to understand earlier implementation patterns.
- welle.io is a specialized DAB/DAB+ receiver, not a general-purpose VHF/UHF SDR console. General-SDR cells are marked `n/a` rather than treated as defects.
- No hardware was used. No external receiver was benchmarked. “Present” means the audited source exposes the function, not that ChromaSDR matches its performance or completeness.
- Matrix legend: **✓** demonstrated; **P** partial/subset or materially different implementation; **—** not demonstrated in the audited baseline; **n/a** not applicable to that receiver's role.

### Licensing boundary

This audit compares behavior and architecture. It does not authorize copying GPL/AGPL implementation code into ChromaSDR. Future DSP, protocol, or decoder work should use clean-room implementations, permissively licensed dependencies, or separately reviewed license-compatible components. Any new dependency needs its own license and distribution review. The MIT status of one old SDRSharp revision must not be generalized to current SDRSharp.

## 2. Per-application function inventory

### 2.1 SDRSharp / SDR#

Source: [current documentation](https://airspy.com/downloads/SDRsharp_Big_Book_2024.pdf), [last MIT tree `4e3252b`](https://github.com/cgommel/sdrsharp/tree/4e3252bfd77a57cefd7d57c2f7c053d6b0376188).

- **Audio pipeline:** bounded `FloatFifoStream` producer/consumer handoff and callback-based output; stereo `MonitorAF` processing before mute, pan, and volume; output-device selection.
- **Broadcast:** WFM stereo and RDS workflows.
- **Receiver DSP:** Correct IQ and Swap I/Q; audio filtering, AGC, and noise blanking.
- **Spectrum and tuning:** configurable FFT behavior, spectrum/waterfall workflow, frequency manager/database/groups, scanning.
- **Remote/multi-channel:** SpyServer and slices.
- **Capture:** WAV-IQ recording and audio recording workflows.
- **Ecosystem:** plugin-oriented workflow, but the current host is closed-source and its plugin surface is not a source-level compatibility target for ChromaSDR.

### 2.2 Gqrx 2.17.7

Source: [pinned v2.17.7 tree](https://github.com/gqrx-sdr/gqrx/tree/v2.17.7).

- **Audio:** PortAudio/Pulse backends; explicit output-device enumeration and persistence; 48 kHz stereo sink; NBRX dual-mono and WFM mono/stereo handling; monitor gain and mute.
- **Recording/playback:** WAV recording before monitor gain; UDP S16LE audio output; WAV playback; SigMF recording.
- **Control/network:** remote-control connections, including multiple connections and remote I/Q-recording control.
- **Decoder:** AFSK1200.
- **Receiver workflow:** AM/FM/SSB and FFT-only operation, saved sessions, spectrum/waterfall, bookmarks, and device configuration.

### 2.3 SDR++ `cd06c7d`

Source: [pinned tree](https://github.com/AlexandreRouma/SDRPlusPlus/tree/cd06c7d).

- **Demodulation:** per-VFO IF chains; NFM, WFM, AM, DSB, USB, CW, and RAW; WFM pilot and L–R extraction with RDS; de-emphasis and CTCSS.
- **DSP:** adaptive blanking and FM IF noise reduction.
- **Audio:** output-device and output-rate selection.
- **Recording:** audio and baseband WAV recording with format options, silence gating, and templates; file source; IQ export over TCP/UDP.
- **Sources:** rtl_tcp controls including PPM, direct sampling, offset, and bias; SpyServer.
- **Management:** scanner, frequency manager, and scheduler.
- **Integration:** rigctl/server and a module ecosystem.

### 2.4 SDRangel `99773b14`

Source: [pinned tree](https://github.com/f4exb/sdrangel/tree/99773b14).

- **Topology:** multi-channel device sets and downchannelizer; multiple audio outputs and network audio.
- **Demodulation:** SAM; NFM with CTCSS/DCS and RF/AF bandwidth/deviation controls; BFM stereo/RDS.
- **DSP:** WDSP and RNNoise paths.
- **Spectrum:** markers, calibration, histogram, 3D views, and export.
- **Management:** presets, workspaces, channel analyzer, scanner, and frequency manager.
- **Capture:** triggered and channelized IQ, SigMF, and WAV-IQ.
- **Integration:** REST, WebSocket, rigctld, and MCP surfaces.
- **Decoders:** ADS-B, AIS, APRS, FT8, APT, WEFAX, 802.15.4, DAB, DRM, ATV, DATV, and additional channel plugins.

### 2.5 CubicSDR `7fc2fbe`

Source: [pinned tree](https://github.com/cjcliffe/CubicSDR/tree/7fc2fbe).

- **Topology:** multi-demodulator stereo mixing.
- **Audio:** RtAudio device, sample-rate, and latency controls; a 150 ms prebuffer with stale-buffer dropping and peak normalization.
- **DSP:** real AM DC blocking; liquid-dsp FM; WFM stereo pilot PLL.
- **Displays:** spectrum, waterfall, scope, and constellation.
- **Management/capture:** rich bookmark groups with XML persistence and configurable audio WAV recording.

### 2.6 welle.io `0bda40b`

Source: [pinned tree](https://github.com/AlbrechtL/welle.io/tree/0bda40b).

- **DAB stack:** complete DAB/DAB+ OFDM, FIC, MSC, MP2/AAC audio, DLS, MOT, SPI, and TII handling.
- **Input:** rtl_tcp with reconnect, prebuffering, and AGC controls.
- **Raw files:** recording and playback of u8, s8, s16le, s16be, and cf32 sample formats.
- **Audio:** QAudioSink stereo ring buffer, default-output following, and underflow silence.
- **Interfaces:** CLI plus HTTP/JSON, MP3, and FLAC outputs.
- **Scope:** a reference for robust DAB input/audio buffering and file-format handling, not for general analog receiver parity.

### 2.7 Quisk `96c7d129`

Source: [pinned tree](https://github.com/jimahlstrom/quisk/tree/96c7d129).

- **Topology:** multiple receivers and subreceivers.
- **Audio:** six audio drivers with device, rate, and latency diagnostics.
- **Receiver DSP:** channel filters and BFO; peak AGC; three-level blanker; auto-notch; WDSP noise reduction; I/Q correction.
- **Meters/displays:** S-meter, audio FFT, scope, and bandscope.
- **Capture:** WAV-IQ record and playback.
- **Management/integration:** favorites with repeater/tone data; external digital-mode integration; TCI and remote-head operation.

### 2.8 OpenWebRX+ `7f7a62fc`

Source: [pinned tree](https://github.com/luarvique/openwebrx/tree/7f7a62fc) and [feature/licensing README](https://github.com/luarvique/openwebrx/blob/7f7a62fc/README.md).

- **Topology:** multi-user web SDR with per-client demodulators and multiple SDR devices.
- **Audio:** AudioWorklet stereo output with hardware-rate negotiation and ADPCM; background audio chopper and WSJT queue.
- **Demodulation:** selector low/high cutoff, BFO, and passband shift; SAM; WFM stereo with external `redsea` RDS.
- **DSP/squelch:** spectral noise subtraction and SNR squelch.
- **Spectrum interaction:** pan, zoom, range controls, themes, and overlays.
- **Management:** bookmark scanner and groups.
- **Protocols:** WebSocket control, FFT, and audio delivery.
- **Decoders:** large registry spanning voice/data, aviation, maritime, amateur, weather, and other modes.

## 3. Cross-app feature matrix

The matrix compares breadth, not quality. In particular, “multi-channel” is not one architecture: SDR# slices, SDRangel device sets, CubicSDR demodulators, Quisk subreceivers, OpenWebRX+ clients, and ChromaSDR device panes solve different problems.

### 3.1 Receiver, audio, and management

| Capability | Chroma | SDR# | Gqrx | SDR++ | Angel | Cubic | welle | Quisk | OWRX+ |
|---|---|---|---|---|---|---|---|---|---|
| Analog receive/spectrum workflow | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | n/a | ✓ | ✓ |
| SAM | ✓ | — | — | — | ✓ | — | n/a | — | ✓ |
| WFM stereo | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | n/a | — | ✓ |
| RDS | ✓ | ✓ | — | ✓ | ✓ | — | n/a | — | ✓ |
| CTCSS/DCS | ✓ | — | — | P | ✓ | — | n/a | P | — |
| Output-device selection | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | P | ✓ | — |
| Bounded/stale-aware audio buffering | ✓ | ✓ | — | — | — | ✓ | ✓ | — | ✓ |
| Audio filtering/AGC/NR | P | ✓ | — | ✓ | ✓ | P | n/a | ✓ | ✓ |
| I/Q correction | ✓ | ✓ | P | — | — | — | n/a | ✓ | — |
| Rich spectrum interaction | P | P | P | P | ✓ | ✓ | n/a | ✓ | ✓ |
| Frequency manager/groups | P | ✓ | P | ✓ | ✓ | ✓ | P | ✓ | ✓ |
| Adaptive scan | ✓ | P | — | ✓ | ✓ | — | n/a | — | P |
| Activity history/sensing/entropy | ✓ | — | — | — | — | — | — | — | — |
| Multi-channel/multi-device topology | ✓ | ✓ | — | P | ✓ | ✓ | — | ✓ | ✓ |

### 3.2 Capture, interoperability, and ecosystem

| Capability | Chroma | SDR# | Gqrx | SDR++ | Angel | Cubic | welle | Quisk | OWRX+ |
|---|---|---|---|---|---|---|---|---|---|
| Audio WAV recording | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ | — | — | ✓ |
| IQ capture/playback | ✓ | P | ✓ | ✓ | ✓ | — | ✓ | ✓ | — |
| WAV-IQ interchange | ✓ | ✓ | ✓ | ✓ | ✓ | — | — | ✓ | — |
| SigMF | ✓ | — | ✓ | — | ✓ | — | — | — | — |
| Remote IQ source | ✓ | ✓ | — | ✓ | — | — | ✓ | ✓ | — |
| SpyServer | ✓ | ✓ | — | ✓ | — | — | — | — | — |
| Network audio | — | — | ✓ | — | ✓ | — | — | — | ✓ |
| Web/API/control surface | — | — | P | P | ✓ | — | ✓ | P | ✓ |
| Decoder ecosystem | P | P | P | P | ✓ | — | ✓ | P | ✓ |
| Embedded scripting | ✓ | — | — | — | — | — | — | ✓ | — |
| Explicit Pluto TX/RX duplex | ✓ | — | — | — | — | — | — | — | — |

## 4. ChromaSDR present / partial / missing assessment

### Present

- **Essential receiver** supports RTL-SDR, Pluto RX, rtl_tcp and SpyServer sources. It includes a live Metal spectrum and waterfall, click and unit-aware tuning, FM, stereo WFM with native RDS, envelope AM, USB, LSB, CW, raw I/Q, gain, squelch and per-device LO trim. See [handoff](HANDOFF.md#in-the-app) and [architecture](architecture.md#data-flow).
- **Two-device workspace:** independent sessions, optional linked tuning, duplicate-device protection, and one selectable speaker source. This is distinct from multiple VFOs within one RF span.
- **Adaptive scanning:** merged scan results, extra dwell on newly active/changing signals, and per-pane operation. See [ScanEngine.swift](../Sources/ChromaSDRFeatures/ScanEngine.swift#L101-L115).
- **Activity Atlas and sensing:** persisted spectrum history, energy/interference/occupancy analysis, normalized entropy, flatness, crest factor, occupied bandwidth, and noise-relative occupancy. See [ActivityAtlas.swift](../Sources/ChromaSDRFeatures/ActivityAtlas.swift#L18-L58) and [SignalStatisticsAnalyzer.swift](../Sources/ChromaSDRCore/DSP/Sensing/SignalStatisticsAnalyzer.swift#L22-L35).
- **IQ integrity and playback:** indexed buffers, continuity/gap accounting, raw float32 + JSON capture, pre-roll clips, bounded playback, seek, decoder selection, and 0.5–4× transport. Raw capture remains upstream of correction. See [IQCorrection.swift](../Sources/ChromaSDRCore/DSP/IQCorrection.swift#L92-L159) and [RecordingPlayer.swift](../Sources/ChromaSDRApp/RecordingPlayer.swift#L411-L467).
- **Audio processing and recording:** 48 kHz high/low/notch filters, RMS AGC, I/Q impulse blanking, pre-volume mono 16-bit WAV, and squelch silence. See [AudioDSP.swift](../Sources/ChromaSDRCore/DSP/AudioDSP.swift#L5-L89) and [AudioRecorder.swift](../Sources/ChromaSDRFeatures/AudioRecorder.swift#L54-L122).
- **Output-device selection:** live and IQ-playback pickers expose system default or an explicit device, persist UID/ID, show the effective route, and report unavailable-device fallback. See [ReceiverPane.swift:334–375](../Sources/ChromaSDRApp/ReceiverPane.swift#L334-L375), [ReceiverSession.swift:146–205](../Sources/ChromaSDRApp/ReceiverSession.swift#L146-L205), and [RecordingPlayer.swift:527–568](../Sources/ChromaSDRApp/RecordingPlayer.swift#L527-L568).
- **Specialized features:** Robot 36 SSTV, legacy 802.11a/g inspection, OFDM/OFDMA primitives and heuristic allocation recovery, embedded Python with a restricted command bridge, and finite Pluto TX bursts with TX-off verification. See [architecture](architecture.md#modules) and [handoff](HANDOFF.md#current-state).
- **SAM/NFM:** carrier-tracking synchronous AM, selectable deviation/de-emphasis, CTCSS/DCS decoding, and tone/code squelch.
- **Spectrum interaction:** pan/zoom, dB range, waterfall controls, bookmark markers, and reference overlay.
- **Frequency Manager:** named lists/groups, notes/tags, bandwidth metadata, search, bounded JSON import/export, and legacy migration.
- **Interchange/remote:** native `.iq`, SigMF, stereo WAV-IQ, rtl_tcp, and SpyServer with a pong-barrier retune path.

### Partial

- **Audio output:** bounded `AudioOutput`, CoreAudio routing, played-back completion, observable counters/errors, direct-tone/simulator/live-RTL probes, and playback resampling are implemented. Acoustic SPL and sustained speaker monitoring remain unmeasured. See [AudioOutput.swift](../Sources/ChromaSDRFeatures/AudioOutput.swift) and [validation](validation.md).
- **Audio recording:** mono/stereo WAV is recorded before monitor volume and works while muted. The bounded asynchronous writer moves disk I/O off the receive actor and selected-slice metadata is supported. Templates and audio/baseband recording modes remain absent. See [AudioRecordingWriter.swift](../Sources/ChromaSDRFeatures/AudioRecordingWriter.swift#L31-L109).
- **Demodulation** includes SAM, DSB, NFM CTCSS/DCS, stereo WFM and native RDS. [Recorded broadcasts](wfm-stereo-rds-design.md#recorded-broadcast-results) verified RDS metadata. The [local RTL-SDR survey](wfm-stereo-rds-design.md#local-field-survey) yielded no complete groups. See [Demodulator.swift](../Sources/ChromaSDRCore/DSP/Demodulator.swift), [WFMStereoDecoder.swift](../Sources/ChromaSDRCore/DSP/WFM/WFMStereoDecoder.swift), and [RDSDecoder.swift](../Sources/ChromaSDRCore/DSP/RDS/RDSDecoder.swift).
- **Spectrum:** FFT controls and pan/zoom/range/overlays are implemented. Calibration, histogram/3D/export, and direct passband/BFO manipulation remain. See [SpectrumScale.swift](../Sources/ChromaSDRCore/DSP/SpectrumScale.swift).
- **Frequency management:** groups, notes/tags, bandwidth metadata, search, and import/export are implemented. Scan-range scheduling and hardware bandwidth application remain. See [FrequencyList.swift](../Sources/ChromaSDRFeatures/FrequencyList.swift).
- **Remote/multi-channel:** rtl_tcp, SpyServer, two device panes, two-slice VFOs, UDP audio, a localhost authenticated control API with CLI client, and a loopback-only receive-only rigctl server are implemented.
- **Decoders:** SSTV, legacy Wi-Fi inspection, and OFDMA tooling are real but narrow. They do not constitute the broad decoder ecosystems in SDRangel or OpenWebRX+.

### Missing

- A general plugin/module host.
- Spectrum calibration/export and scan-range scheduling.
- Additional protocol decoders beyond AX.25/APRS, POCSAG, Morse, and DTMF.

## 5. Concrete defects versus missing features

### Correctness defects and repairs in the working tree

| ID | Defect | Current source state | Required closure |
|---|---|---|---|
| D1 | AM DC-blocker result was computed but never assigned to `envelope[index]`, so the output remained the raw envelope. | [Demodulator.swift](../Sources/ChromaSDRCore/DSP/Demodulator.swift) now writes the blocked value. [AMDemodulatorTests.swift](../Sources/ChromaSDRTests/AMDemodulatorTests.swift) covers DC rejection, rumble, and split-buffer equivalence. | Closed: registered and passing in debug/release. |
| D2 | A scan step wider than the receiver sample-rate span could leave unobserved gaps. | [ScanEngine.swift:132–141](../Sources/ChromaSDRFeatures/ScanEngine.swift#L132-L141) rejects the configuration before device start. [ScanCoverageTests.swift](../Sources/ChromaSDRTests/ScanCoverageTests.swift) covers rejection, end inclusion, contiguous windows, and restoration after failure. | Closed: registered and passing in debug/release. |
| D3 | Live/playback audio could report optimistic or non-real engine state, and playback transport did not yet have bounded, rate-aware PCM scheduling. | [AudioOutput.swift](../Sources/ChromaSDRFeatures/AudioOutput.swift#L174-L289), [RecordingPlayer.swift:12–145](../Sources/ChromaSDRApp/RecordingPlayer.swift#L12-L145), and [RecordingPlayer.swift:340–394](../Sources/ChromaSDRApp/RecordingPlayer.swift#L340-L394) now track engine state, pending frames, completions, drops, failures, and generations. | Exercise live and playback paths with the offline renderer and simulator; test interruption/restart and late-buffer behavior. |
| D4 | Playback speed needed audio time-scaling rather than unchanged-pitch chunk playback. | [PlaybackAudioResampler.swift](../Sources/ChromaSDRFeatures/PlaybackAudioResampler.swift#L29-L63) provides rate-aware linear resampling and resets on rate/seek/mode changes. | Verify 0.5×/1×/2×/4× duration and pitch across uneven chunks and discontinuities. |
| D5 | WAV disk writes needed to leave the serial receive/DSP actor without creating an unbounded queue. | [AudioRecordingWriter.swift](../Sources/ChromaSDRFeatures/AudioRecordingWriter.swift#L31-L109) bounds pending frames/items, preserves order, propagates failures, and drains on finish. | Test queue-full, disk/format failure, ordered pre-volume PCM, and finalization while the receiver is active. |
| D6 | New AM and scan test files existed but were not registered in the dependency-free runner at the audit snapshot. | [Main.swift](../Sources/ChromaSDRTests/Main.swift) now registers all receiver, WFM/RDS, VFO, DSB, UDP, bias-tee, control API, rigctl, AX.25, POCSAG, Morse, DTMF, noise-reduction, registry, and motion suites. | Closed: 722/722 tests pass in debug and release. |

### Missing features, not defects

The remaining product gaps are additional protocol decoders. WFM stereo/RDS, multi-slice VFOs, DSB, UDP audio, bias tee, localhost control, selectable output rate, spectral noise reduction, AX.25/APRS, POCSAG, Morse, DTMF, motion clips, WAV playback, SAM, NFM CTCSS/DCS, spectrum controls, the Frequency Manager, SpyServer, and SigMF/WAV-IQ interchange are implemented.

## 6. Prioritized implementation roadmap

### P0 — Correctness and audio completion

1. **Finish the current audio round.** Register all new suites; run debug/release tests; complete live/playback interruption, mute/volume, recording-independence, and engine-state validation.
2. **Validate output-device selection.** Exercise the new live/playback pickers, UID/ID persistence, effective-route and fallback notices, unavailable devices, default-output changes, and route reconciliation. Keep one speaker source across panes.
3. **Ship WAV playback.** Open audio WAV independently of `.iq`, expose transport/seek/rate/volume, and share bounded scheduling and status reporting with IQ playback.
4. **Close D1/D2/D6.** Keep AM recurrence and scan-coverage regressions registered and green before adding demodulators or scan features.
5. **Exercise recording lifecycle.** Verify configuration changes, pause/seek/decoder-switch/EOF/close, disk-full, queue-full, and app shutdown behavior. Preserve pre-monitor gain and squelch silence semantics.

### P1 — Implemented: SAM, CTCSS, spectrum interaction, and frequency manager

1. **Synchronous AM:** carrier detection/lock, phase correction, DC handling, mono fallback, and state reset. Validate with carrier offset, phase noise, fading, weak-signal, and split-buffer fixtures before UI exposure.
2. **CTCSS/DCS:** tone detection and squelch integration; test exact/near frequencies, reversals, false openings, and interaction with existing squelch/scanning.
3. **Spectrum interaction:** markers, passband/BFO editing, zoom/pan or equivalent navigation, calibration/range controls, and export. Preserve correct frequency mapping across FFT size, sample rate, retunes, and linked panes.
4. **Frequency manager:** grouped/tagged bookmarks, notes, ranges, scan scheduling, and import/export. Build on `BookmarkStore` and adaptive scanning; keep persistence migration and duplicate handling deterministic.

### P2 — Implemented: WFM stereo/RDS, multi-slice, SpyServer, and interchange

1. **WFM stereo/RDS** includes pilot tracking, L–R recovery, frame-aware audio and native RDS. See the [WFM stereo/RDS design](wfm-stereo-rds-design.md) for broadcast tests, sustained replay and field measurements.
2. **Multi-slice VFO:** implemented with one device owner, serial DSP fan-out, independent slice state, one selectable audio source, and a 3.2 MS/s cap. See the [multi-slice design](multi-slice-design.md).
3. **SpyServer:** separate remote-source protocol with explicit host/port, capability/settings exchange, reconnect, readback, and diagnostics. Retain rtl_tcp as a distinct path.
4. **SigMF and WAV-IQ:** metadata mapping, sample-format conversion, import/export, and round-trip fixtures from Gqrx/SDRangel/SDR#/Quisk while preserving the existing `.iq` + JSON workflow.

### P3 — Decoders and ecosystem

1. Select decoders by user need and validation feasibility; do not clone the entire SDRangel/OpenWebRX+ registry.
2. Extend the maintainable decoder registry with additional protocol decoders, bounded background scheduling, progress/error reporting, and deterministic fixtures before real-signal claims.
3. Consider rigctl/WebSocket surfaces and a module host after real-signal validation and a licensing decision. Localhost HTTP control and UDP audio are implemented.

## 7. Explicit non-goals and deferred items

- No claim of RF, sensitivity, latency, CPU, memory, or UI parity with any reference application.
- No copying or translation of GPL/AGPL source into ChromaSDR. Behavior-level study and clean-room implementation only unless a license review approves a component.
- No general-purpose or automatic TX. Preserve direct single bursts, the watchdog and TX-off. Keep RTL-SDR receive-only.
- No web/multi-user receiver, full SDRangel-style channel ecosystem, or exact SDR# plugin-host clone in the current roadmap.
- No full DAB/DAB+ stack unless promoted to a deliberate product feature; welle.io is a specialized reference, not a parity target.
- Bias tee remains default-off, capability-gated to known RTL-SDR Blog models, explicitly confirmed, and forced off on cleanup; physical voltage behavior remains unvalidated.
- No CubicSDR-style 150 ms prebuffer or SDRSharp-style FIFO size adopted blindly; choose limits from measured live/playback behavior.
- No “real decoder” or audible-quality claims from synthetic fixtures alone.

## 8. Validation requirements

### Automated and simulator validation

- Run `swift build`, `swift run ChromaSDRTests`, `swift build -c release`, and `swift run -c release ChromaSDRTests` on the final integrated tree. Confirm every new suite is registered and counted.
- Audit evidence: `swift run --scratch-path /tmp/chromasdr-ecosystem-audit-build ChromaSDRTests` and `swift run -c release --scratch-path /tmp/chromasdr-ecosystem-audit-build ChromaSDRTests` each passed **264/264** without hardware. This count includes the audio and audio-device suites but not the unregistered AM/scan suites described in D6.
- Audit baseline: **722/722** debug and release tests pass, including WFM/RDS, VFO/multi-slice, DSB, UDP, bias tee, control API, rigctl, output rate, noise reduction, AX.25, POCSAG, Morse, DTMF, decoder registry, motion, NFM, spectrum, frequency manager, interchange, and SpyServer suites.
- **Audio:** offline-rendered nonzero PCM; start/stop/mute/volume; engine failure and restart; bounded pending frames; late-buffer drop; stale completion generations; output-device resolution/fallback/persistence; recording works muted and before monitor gain.
- **Playback:** 0.5×/1×/2×/4× duration and pitch, uneven chunk boundaries, seek, pause/resume, discontinuity, mode/rate change, EOF, decoder switch, close, and live receivers continuing independently.
- **Recording:** ordered PCM and silence, queue-full, disk-full/write failure, format change, configuration finalization, sidecar metadata, and shutdown draining.
- **AM/scan:** retain D1/D2 regressions; add long split-buffer runs and prove invalid scans never start a device.
- **SAM/CTCSS:** carrier offset/phase noise/fading/weak signal; exact and adjacent CTCSS/DCS; false-open and squelch interaction tests.
- **Spectrum/frequency manager:** coordinate mapping across sample rates/FFT sizes, persistence migration, duplicate/import validation, and pane isolation.
- **WFM/RDS:** pilot loss, stereo blend/mono fallback, multipath/noise, de-emphasis, RDS framing and error cases.
- **Multi-slice/SpyServer:** device ownership, independent tuning/filter state, audio selection, reconnect/capability/readback, bounded queues, and measured CPU/memory at supported rates.
- **Interchange:** SigMF/WAV-IQ round trips, sample-format conversion, metadata preservation, malformed files, long captures, and compatibility fixtures from the pinned reference baselines.

### Hardware and release validation

- Use the deterministic simulator for repeatable UI and lifecycle tests. Hardware tests require an explicitly available device and a validation log; this audit used none.
- Validate audible live/playback output, output-device hot changes, long recordings, unplug/reconnect, sustained highest-rate operation, and actual decoder captures before making real-world claims.
- Preserve Pluto safety tests and TX-off verification for every stop/error/disconnect/cancel path.
- Update [HANDOFF.md](HANDOFF.md) when these capabilities or verification results change. Keep the audited baseline and pinned external revisions visible so later comparisons do not silently mix versions.

## 9. Bottom line

ChromaSDR now covers the essential single-receiver workflow plus broadcast stereo/RDS, multi-slice VFOs, UDP audio, safe bias tee, localhost control, loopback rigctl, selectable output rate, spectral noise reduction, AX.25/APRS, POCSAG, Morse, DTMF, and motion clips. Its remaining ecosystem gaps are real-signal validation, remote UI/WebSocket surfaces, and additional decoder ecosystems rather than core tuning, FFT breadth, spectrum controls, or frequency management.
