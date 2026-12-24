# ChromaSDR Architecture

## Data Flow

```text
RTL-SDR / Pluto / SoapySDR / rtl_tcp / SpyServer
  → producer index → bounded AsyncStream<IQBuffer> → session worker
      ├─ optional IQCorrector → processed receive path
      ├─ IQCapture → IQRecorder → float32 + JSON
      ├─ ReceiverProcessor → configurable SpectrumAnalyzer → peak trigger → clip writer
      │                    ├─ latest display slice → bitmap or Metal / sensing / Activity Atlas / signal metrics
      │                    └─ Demodulator → AudioDSP → limiter → AudioOutput / async WAV writer
      │                              └─ WFM stereo/RDS tap → RDSDecoder
      │                              └─ VFODemodulatorBank → selected slice audio only
      │                              └─ DecoderRegistry → AX.25/APRS packets
      │                              └─ MotionClipRecorder → raw IQ clips
Control API → localhost HTTP/JSON bearer auth → active ReceiverSession
Rigctl → loopback-only receive-only line protocol → selected VFO
      └─ bounded FM data queue → SSTVReceiver → image and progress → PNG

Separate scan session → ScanEngine → merged signals → workspace tuning
IQPlaybackSource → pull-based worker → spectrum and SSTV (Robot 36 or PD120), AX.25, AIS, ADS-B, UAT or legacy OFDM
RecordingPlayback → optional Demodulator → AVAudioEngine
WAVPlaybackReader → bounded 48 kHz layout-aware chunks → AudioOutput
IQPlaybackSource → native .iq / SigMF / WAV-IQ reader → spectrum/audio/decoders
UDPAudioSink → bounded S16LE mono/stereo datagrams
DuplexRadio → shared RX stream + streamed or finite TX → synchronous TX-off
```

## Modules

| Module | Responsibility | Main-thread work |
|---|---|---|
| `ChromaSDRCore` | Models, FFT, analog/stereo/RDS demodulation, VFO slices, sensing, OFDM, SSTV, duplex policy | None |
| `ChromaSDRHardware` | Dynamic C bindings, local/SoapySDR/rtl_tcp/SpyServer devices, Pluto TX/RX | None |
| `ChromaSDRFixtures` | Test and development devices injected through `DeviceRepository`. Excluded from the app. | None |
| `ChromaSDRFeatures` | Scanning, detection, bookmarks/frequency lists, capture, SigMF/WAV-IQ, WAV, PNG, history, IQ/WAV playback, receiver processor, audio output/CoreAudio/UDP, control API, loopback rigctl, decoder registry, motion clips | None |
| `ChromaSDRScripting` | Optional per-run Python interpreter and structured command bridge | None |
| `ChromaSDRApp` | SwiftUI views, bitmap and Metal rendering, audio, receiver workspace and sessions | Presentation and command coordination |
| `ChromaSDRHost` | Entry point for the packaged app | Loads enabled feature packs before creating a workspace |
| `ChromaSDRLauncher` and `ChromaSDRBuiltins` | SwiftPM entry point and static pack registry | Provide the same tools to local runs and tests |
| `ChannelsPack`, `SatellitePack`, `AnalysisPack`, `TrafficPack`, `PythonPack`, `ControlPack`, `RTLOscillatorPack` | Optional tools | Supply typed factories at startup |

The OFDM library supports generic prefix removal, FFT, pilot correction and demapping, including independent streams with caller-specified OFDMA allocations and heuristic allocation recovery. The [legacy Wi-Fi recording decoder](ofdm-channelization-design.md) adds acquisition, pilot-based carrier and sampling clock tracking, FEC and management-frame parsing. Robot 36 has a dedicated FM discriminator. Neither decoder takes input from the display FFT. The duplex permit policy is enforced by the Pluto hardware backend.

Receiver DSP defaults are inert: audio filtering/AGC/blanking/spectral noise reduction, I/Q correction, and non-default spectrum settings are opt-in. Noise reduction uses per-channel Accelerate FFT overlap-add before filters and AGC with fixed 512-sample latency. Weak FM measures background power inside the mono passband and smooths the attenuation across time and frequency. Raw I/Q capture remains upstream of correction; spectrum, demodulation, video, and clips use the corrected stream. Signal statistics are computed from the display spectrum at the sensing cadence.

`IQPlaybackSource` paces I/Q reads against a monotonic clock. Caller processing time counts toward the next deadline. Pause, seek and changes of playback rate reset that clock. When the audio renderer starts, the player can read ahead by 80 ms to absorb scheduling jitter. WFM playback uses the live demodulator’s Weak FM option and keeps both output channels in sync when switching filters.

`AudioOutput` owns the AVAudioEngine graph, bounded scheduling, played-back completion accounting, device routing, and status/drop telemetry. Hardware completion uses `.dataPlayedBack`; offline manual rendering uses `.dataRendered`. The receiver demodulates and records at 48 kHz; optional 44.1/48/96 kHz speaker output uses bounded per-channel resampling with output-rate frame accounting. WAV disk writes use a bounded serial worker, and direct WAV playback feeds the same output component. A memoryless soft limiter bounds demodulated PCM before recording and monitoring.

WFM demodulates the multiplex at input rate, decimates the real MPX to 96 kHz, then recovers the 19 kHz pilot/38 kHz L−R and 57 kHz RDS paths. `VFODemodulatorBank` keeps one stateful demodulator per slice while the processor retains one FFT, raw capture path, renderer, and WAV writer. Only the selected slice feeds audio/WAV/UDP. `UDPAudioSink` converts interleaved frames to S16LE on a bounded worker; bias tee is an optional default-off Hardware capability.

`ControlAPIServer` is disabled by default and binds only to `127.0.0.1`. It authenticates a generated bearer token before dispatching each request. The main-actor adapter serializes commands and checks the active pane and device before mutation and again after receiver updates. A receiver retune shifts all slices together. A VFO retune moves only the selected slice within the current span.

The [Control API](control-api.md) reads cached device settings and a per-session spectrum summary. The receive worker finds the peak at display cadence and includes the cumulative complex sample count. The adapter withholds the summary until its center and rate match the active VFO set. Polling status requires no device I/O and sends no FFT bins.

`ChromaSDRTests` imports the same workspace and session types through package access. A separate launcher keeps SwiftUI startup out of workspace tests.

`DecoderRegistry` schedules bounded decoder work on one serial utility queue and invalidates superseded results. `MotionClipRecorder` detects spectrum-frame changes and retains bounded raw I/Q pre/post-roll without copying in sample loops.

Multi-device operation uses one `ReceiverSession` model per pane. Sessions own independent device, DSP, scan, capture, and shutdown state. A workspace container selects layout, linked tuning, and the single audio-producing session.

## Feature packs

The [plugin guide](plugins.md) covers installation, removal and startup preferences. The packaged executable is `ChromaSDRHost`. Its only project dependencies are `ChromaSDRApp` and the scripting worker. The host reads the disabled and removed pack IDs once at startup, then opens each enabled Mach-O bundle from `Contents/PlugIns` with local, immediate symbol resolution. The manager reports missing modules, loader errors and mismatched registrations independently. Loaded Swift code stays resident until exit. Changing the selection leaves open views and in-flight radio operations intact.

Each pack supplies typed factories to [FeaturePacks](../Sources/ChromaSDRApp/FeaturePacks.swift). The [RTL Oscillator pack](../Sources/RTLOscillatorPack) registers an optional per-session transmitter and text listener. Its DSP consumes device-neutral I/Q and adapts the selected rate to 65,536 S/s. The host keeps RTL descriptors receive-only for I/Q and dispatches keyed sends through the pack. Analysis owns the per-pane sensing actor. Python creates a console on first use in each workspace. Channels, Satellite, Traffic and Control supply their respective tools and configuration views. The host owns radio leases, shutdown, shared models, recording playback, common DSP and transport services. A pack can use the same session as the core controls. Disabling a pack leaves shared services available to other workflows, including playback of traffic recordings.

These are trusted, build-matched Swift modules. The C entry point transfers one retained factory object to the host. Its version covers the Swift contract and must change when the binary interface changes. Rebuild the entire app together. Removing a bundled pack changes its per-user installation state. The signed originals stay sealed in the app for reinstallation.

The [plugin development guide](plugin-development.md) walks through the native tool ABI and adds a Swift panel to both launch paths.

To add an in-tree pack, use [ChannelsPack](../Sources/ChannelsPack/Registration.swift) as a small example.

1. Add a stable `PackID`, summary and typed content case. Give the host an optional factory and a control that appears when the factory is present.
2. Add a SwiftPM target depending on `ChromaSDRApp`. Export `ChromaSDR_<ID>_v1` and register its factory with `ChromaSDRBuiltins` for tests and `swift run ChromaSDR`.
3. Add the ID to `scripts/build-app.sh`. The linker resolves the pack against the executable with `-bundle_loader`, sharing host type metadata. Sign the inner modules before signing the app.
4. Run the [pack checks](testing.md#feature-packs-and-waterfall) and exercise both launch configurations.

## Installable tools

[Peak Meter](../Examples/PeakMeter) demonstrates a separate C interface for tools that consume receiver spectrum snapshots. Build it with `Examples/PeakMeter/build.sh`. The result is a signed, single-file Mach-O `.bundle` with an embedded `__TEXT,__info_plist`. Include an integer `ChromaSDRToolAPI` of 1, `CFBundleIdentifier`, `CFBundleName` and `CFBundleShortVersionString`. Export both C functions below. Calls run on the main actor.

```c
void *ChromaSDR_CreateTool_v1(void);
void ChromaSDR_UpdateTool_v1(void *controller, double centerHz, double sampleRateHz,
                             const float *binsDBFS, int32_t count);
```

The factory returns a retained AppKit view controller or null. The host owns the returned reference. The update receives a borrowed controller pointer and a borrowed low-to-high array of spectrum powers valid for that call. Zero bins and a null pointer mean no live spectrum. Set `preferredContentSize` and keep updates brief. The tool receives display snapshots at UI cadence and has no radio lease.

[ToolStore](../Sources/ChromaSDRApp/NativeTools.swift) checks the metadata, a 64 MiB size limit and the code signature before installation. Ad hoc signatures are accepted for local builds. This check establishes file integrity only. The user approves a specific file and is responsible for trusting the publisher. The app copies it to `~/Library/Application Support/ChromaSDR/PlugIns` under a UUID, compares SHA-256 and metadata against the approved original, and records the installation in user defaults. Opening a tool through **Plugins** checks the copy again and resolves both exports. Tools execute in-process with the user's privileges. Removal deletes the managed file and registration. Already loaded native code remains mapped until quit.

## Performance Budget

Live receiver FFTs through 4,096 bins use a layer-backed bitmap. The waterfall stores up to 512 unscaled rows, maps all bins covered by a display pixel to their peak and scrolls the cached colors as rows arrive. Changes to zoom, scale, appearance or size rebuild the visible rows. Larger FFTs and standalone previews use Metal. Both paths share pointer events and the frequency and power overlays. The overlay only depends on new power samples when the cursor or a marker needs them.

- Live display updates target 20 Hz through a latest-only snapshot stream. Clip completion bypasses that stream.
- Producers index I/Q before queueing. RTL-SDR uses 32 blocks and Pluto uses 64 smaller blocks, each allowing 8 MiB of Float I/Q. Consumers track their own gaps. A decoder resets on discontinuity. Only software loss after indexing is measurable.
- Offline analysis pulls bounded chunks and observes indexed recording gaps. Playback speed is CPU-limited.
- Device and DSP work never block the main actor.
- Sample buffers are interleaved `[Float]` to avoid per-sample object overhead.
- The renderer consumes spectrum bins. Metal uploads compact texture data.
- History is bounded; IQ recording streams to disk.
- Allocation and copying are measured before adding accelerators or abstractions.

## Hardware Abstraction

`SDRDevice` is the receive interface the application uses. A device owns its stream and configuration lifecycle. `HardwareManager` discovers and opens local devices. The workspace registers explicit SoapySDR, rtl_tcp and SpyServer sources. `RFPath` identifies the current antenna or sampling path, nominal coverage and any available lock status. `tuningLimitsHz` describes driver representation limits. Missing libraries are represented as `SDRError.libraryMissing`; absence of hardware is a normal state, not an application failure.

`DuplexSDRDevice` extends receive with configuration, streaming, burst and stop operations. The native Pluto backend supplies the device-specific setup and shutdown checks. A dedicated Transmitter pane can share its `DuplexRadio` with the paired Receiver view. The pair uses one physical session. Other radios have independent sessions. A SoapySDR TX session configures one channel, uses driver-defined rate, port and gain information, and serializes writes, deactivation and close. The UI distinguishes driver shutdown from native Pluto TX-off readback. See [workspace lifecycle](multi-device-design.md#lifecycle-and-resources).

### Tracking and traffic

`SatelliteOrbit` calls the [vendored SGP4 C implementation](../Sources/CSGP4/NOTICE). The tracker predicts passes off the sample path and updates the selected VFO’s mixer offset twice per second. User tuning takes precedence. One-time channel schedules preserve whether the receiver was already running.

Each traffic receiver consumes raw I/Q. Surface CPR resolves the latitude and longitude quadrant using explicit reference coordinates. 978 MHz UAT and 1090 MHz ADS-B share the aircraft view. Live Beast and AIVDM outputs pass through bounded queues to network workers, independent of the visual refresh rate.

## Transmission lifecycle

The operator selects a source and output profile in `DuplexPane`. `TXSignalSource` retains file cursors, resampler state, message timing and modulator phase across block boundaries. It generates complex samples for the offline preview, a timed burst or the streaming producer. The microphone uses a bounded input queue. Robot 36 and PD120 convert a still into a timed audio sequence for FM. WFM can mix a pilot and encoded station data with mono program audio. The quantizer and hardware adapter both enforce the complex magnitude limit.

The application keeps transmission off by default. The Transmitter pane can feed a continuous series of buffers or send one timed burst. The backend checks the hardware and waveform, enforces gain and peak limits and owns buffer lifetime. A watchdog covers stalled output. All sessions share the synchronous, idempotent TX-off path. The RTL receiver has a separate [oscillator experiment](hardware-setup.md#check-the-rtl-tuner-oscillator).

`RTLOscillatorPlan` previews one bounded cycle without opening a tuner. The pack can repeat it continuously or to a deadline. Its coordinator reserves the selected USB serial and runs the driver on one worker. The faster settings use a [single-byte PLL update](validation.md#what-the-driver-changes) when the driver exports the needed calls, the tuning path stays the same and the frequency change fits the low fractional byte. The worker holds the repeater lock through these updates, reads live PLL status after each change, then releases it before calling the public driver again. A full retune handles other cases. The frame clock starts after initial acquisition and accounts for the measured USB write time. A missed deadline ends the run. Before keying, the driver checks tuner identity, reference clock, sampling path and library support. It checks synthesizer settings and lock during tuning. Cancellation interrupts the wait between symbols. The worker requests standby and closes the handle before reporting the result. The transmitter page owns sending. Under **Receiver**, **RTL Oscillator…** selects the transmitter and **Fundamental Text…** opens the listener. Changing modes, changing devices or closing the parent cancels work and releases hardware. The termination delegate cancels all active runs, waits for their workers and reports unconfirmed cleanup per the coordinator’s result. The coordinator remembers failed standby or close attempts by serial until a successful cleanup on that tuner. A separate Pluto [measured the fourth harmonic](validation.md#rtl-oscillator-tracking).

[Fundamental text](hardware-setup.md#send-and-receive-fundamental-text) uses a separate [32-FSK frame](../Sources/RTLOscillatorPack/FundamentalText.swift). Twelve sync tones precede a four-bit length, 1–12 payload bytes, CRC-16/CCITT-FALSE over the full length byte and transmitted payload, then ten zero bits. A rate 1/5 convolutional code selects a tone per bit with a position-dependent mask. Each frame takes `42 + 8 × bytes` symbols.

The default payload is UTF-8. Optional packing encodes 4–12 characters in five bits each. The first nibble is 0xB, which makes the first byte a UTF-8 continuation byte. Codes 1–26 represent A–Z, followed by space, period, comma, question mark and exclamation point. Zero bits pad the final byte. The receiver checks CRC before unpacking and requires the decoded text to reproduce the exact packed byte sequence. Earlier UTF-8 receivers discard packed frames.

The [streaming decoder](../Sources/RTLOscillatorPack/FundamentalReceiver.swift) consumes I/Q at the selected input rate and uses the configured symbol duration and relative clock offset. The [325 MHz keyed clock](325mhz.md) moves a nearby clock line with the 32 LO positions. The driver sets tuner bandwidth before the sample rate to preserve the IF. The decoder estimates a common frequency offset across successive tone windows. The listener derives timing from eight phases and searches each for the preamble and legal lengths independently.

In fixed-reference mode at 325 MHz with durations of at least 0.5 seconds, the decoder translates the signal to baseband, projects the 32 tones and a nearby reference, estimates drift over overlapping 1.5-second Hann windows and corrects phase every 125 ms. A bounded history per timing offset searches for new preambles while previous candidates are still pending. The fixed-reference decoder fixes the four length bits for each candidate length and traces up to 32 Viterbi paths in score order. Each must average at least 1.40 and fall within 1.5 total metric units of the best path. A verified frame predicts the next start within one 125 ms bin. Only this boundary can use the lower preamble threshold of 1.08 instead of 1.25. Reference coverage, path score, CRC and text checks still apply. Indexed gaps discard the timing prediction and all accumulated samples. Direct detection retains its single best path and original thresholds.

[FundamentalListener](../Sources/RTLOscillatorPack/FundamentalListener.swift) runs independently of the send worker, checks any reported frequency and sample rate, validates each buffer and stops the selected receiver on exit.

For other centers, `FundamentalChannel` maps each 325 MHz tone to a relative PLL word, then uses the divider and step size at the selected center. Both endpoints compute the same 32 positions. All tones must fit one divider and the tuner limits. The listener tries up to 315 kHz above the center, below it, then on center within the receiver’s bands. The receiver operates on 65,536 complex samples per second after translation and decimation. For direct reception it uses short coherent sums and integrates their powers over a symbol. The input mixer accounts for the relative clock offset, initially +2 ppm for the tested radio pair. A trimmed power estimate and bounded scores limit the effect of a stationary interferer. Up to eight timing phases feed the same preamble and CRC decoder. No harmonic measurements enter either path.

The antenna profile uses stricter gain, peak and burst duration limits than the cabled profile. A 1.5001 GHz tone was validated on the Pluto RX self-monitor with verified TX-off; the external RTL-SDR measurement remained below threshold.

## Scripting Boundary

The launcher dispatches each [Python run](scripting.md) to a child in a new process group. The worker loads libpython and exchanges a JSON request and response through an unlinked temporary file. Stop kills the worker group, then the parent reaps the child. The worker also watches for parent exit. Each run starts with fresh Python state and has the user’s local privileges.

The parent applies the returned commands only after a successful Python run. A receiver supports tuning, sample rate and capture. A transmitter prepares the entire sequence of sends and waits before starting the first step. Burst and streaming plans use the pane’s hardware validation, output limits and shutdown handling. Cancellation discards pending commands and stops an active send.
