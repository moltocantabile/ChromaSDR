# ChromaSDR handoff

Read [AGENTS.md](../AGENTS.md) for the workflow and [CONTEXT.md](../CONTEXT.md) for vocabulary. This baseline covers December 24, 2026. The [original audit](audit.md) records earlier requirements and the [feature review](feature-gaps.md) identifies remaining gaps.

## Current checks

- The [first beta](https://github.com/moltocantabile/ChromaSDR/releases/tag/v0.1.0-beta) uses the original workflow-built app from `3e31d31`, repackaged in a guided DMG. The tag and source archive stayed fixed. The downloaded installer passed checksum and Finder layout checks. The copied bundle matched the original and loaded all seven packs after eject. Use the [release tools on main](release.md) to reproduce this package format.
- The [release matrix](feature-coverage.md) passed 1,162 distinct cases, including the live receiver checks. A separate on-screen check caught a freeze in Activity Atlas. After the layout fix, the app opened and closed the sheet idle and during rtl_tcp reception, saved four traces and compared a reference.
- The [325 MHz link](325mhz.md) recovered 10/10 consecutive frames at 250 ms per symbol and 6/6 at 187.5 ms in a separate run. The R820T/2 keys both its LO and a nearby clock line. The listener derives timing from I/Q and checks each CRC-16 independently. The faster setting is experimental. Keep fixed-reference trials separate when measuring LO-only performance.
- The [legacy OFDM tracker](validation.md#sampling-clock-trials) recovered 24/24 synthetic frames across four rates. Dense 54 Mb/s input still exceeds standalone decoding throughput.
- The [driver search paths](hardware-setup.md#driver-locations) support custom prefixes and absolute library paths. A shared `DuplexRadio` owns paired RX and TX where the backend supports it.
- The [live memory test](validation.md#live-memory-with-seven-packs) measured median physical footprints of 114 MB in the early window and 94 MB after warmup. Median RSS after warmup was 153.3 MiB.

## Earlier measurements and workflows

Open **ChromaSDR → Settings…** (⌘,) for General and Plugins. General controls theme and defaults for the sidebar, waterfall and speaker volume. **Plugins → Install Plugin…** accepts a signed [API 1 tool](architecture.md#installable-tools). Only open trusted code. **Manage Plugins…** removes a managed tool copy or removes an included pack from the next launch. Reinstall included packs from Settings. The [signed app check](validation.md#settings-and-installed-tools) installed, exercised and removed Peak Meter.

Use **Settings → Plugins** to select [feature packs](architecture.md#feature-packs). Channels, Satellite, Analysis, Traffic, Python, Control and RTL Oscillator start enabled. **Core Only** keeps reception, tuning, demodulation, audio, spectrum, waterfall, recording, playback, device controls and transmission. Selection takes effect at the next launch. Use `scripts/build-app.sh` to test the loadable modules. SwiftPM runs use a static registry.

The [seven-pack receiver measurement](validation.md#rtl-oscillator-pack-and-generic-radio-checks) recorded a median physical footprint of 92 MB for one RTL stream with waterfall visible and audio off. Of 30 readings, 28 were under 100 MB. The process peak reached 140 MB and median RSS was 181 MiB.

With the six earlier packs enabled, the [live memory check](validation.md#feature-packs-and-live-memory) measured a median physical footprint of 96 MB with one RTL receiver, a 2,048-bin waterfall and audio off. The previous build measured 168 MB with `footprint`. The final run had 28 of 30 samples under 100 MB. The peak reached 153 MB and median RSS was 189 MiB. Switching to 8,192 bins and back raised the peak to 173 MB, then settled at 97 MB.

The [NFM CPU checks](validation.md#narrowband-fm-cpu-checks) compared all 23-bit DCS inputs and all 50 CTCSS tones. Results matched the earlier detector. The repeated release fixture comparison measured 27.0% versus 26.8% of one CPU core and reduced memory from 150–153 MB to 83–86 MB.

**[Transmitter → Radio → RTL Oscillator](duplex-ui.md#rtl-oscillator)** uses one local R820T/2. **Receiver → RTL Oscillator…** goes to the same transmitter page. The separate `RTLOscillator.bundle` owns message encoding, PLL patterns, continuous and timed execution, transmitter controls, the 32-FSK decoder and listener. The low-level tuner adapter remains in Hardware. Disabling the pack leaves ordinary RTL reception and I/Q transmitters available. Use the Python console for [sequences](scripting.md#send-a-sequence).

Choose **Fundamental text** on the transmitter page or **Receiver → Fundamental Text…** on a compatible idle receiver. Type a center or choose 325, 915 or 920 MHz. Match the center and timing on both ends. The listener tunes within the reported band, uses an advertised rate of at least 65,536 S/s and accepts a relative clock offset. Its independent synchronizer accepts UTF-8 and optional **Pack A–Z** text after CRC-16 validation. Packing is off by default for compatibility. In fixed-reference mode at 325 MHz the listener uses a rolling 1.5 s reference estimate for symbol durations of 0.5 s and up. It can use the last verified boundary to find the next preamble through a fade. A sample gap drops that prediction. Physical performance still depends on the clocks and coupling path.

The December 21 debug build passed all 1,099 tests with the Peak Meter fixture plus the oscillator UI smoke check. The signed build loaded all seven packs and passed deep signature verification. See [325 MHz validation](validation.md#in-band-tracking-and-packed-text) for the bench setup, live passes and offline replays.

The [SoapySDR adapter](hardware-setup.md#soapysdr) accepts native signed CS8/CS16 with driver scaling and CF32. The rate menu includes low-rate and stepped clocks. Receiver defaults, pace diagnostics and rounded clocks use the selected device’s capabilities. TX-only channels stay out of receive-only operations. The signed integer formats passed the simulated driver tests. Physical signed integer devices remain unverified.

[At 325 MHz](validation.md#in-band-tracking-and-packed-text) the earlier fixed reference setting of 1.5 s per symbol recovered READY, NATIVE RADIO and GO back to back in 357 s, each with independent CRC-16. NATIVE RADIO reached 0.604 text bit/s using packing. The signed app missed AIR TEST at 1 and 1.5 s and verified it at 2 s (180 s airtime). The 1.125 s and 1.25 s harness trials also had misses. Compare elapsed time with sample time during longer runs. A capture under load slipped about 1.9 s despite zero reported gaps. [At 915 MHz](validation.md#fundamental-text-on-other-carriers) the final 32-baud run recovered 11/11 frames across the harness and signed app. A 12-byte message takes 4.3125 s. The fastest development trial reached 89.04 payload bit/s at 128 baud. A repeat missed its deadline. The final 920 MHz detector recovered 4/5 frames at 32 baud. No text passed at 433.92 MHz. Clock calibration and coupling remain specific to this pair.

The [earlier 325 MHz diagnostic](hardware-setup.md#earlier-slotted-byte-diagnostic) used the fundamental band. The test receiver stayed at 325.315 MHz. The [in-band phase tracker](validation.md#in-band-clock-tracking-at-325-mhz) accepted all five withheld bytes with `--slots 14 --blocks 48` at 26.00–26.58 seconds per byte (0.301–0.308 payload bit/s). The 16-slot default also passed five out of five. Two faster settings near 22 seconds per byte passed four of five and two of five respectively.

With a local R820T/2, choose **[Receiver → RTL Oscillator…](hardware-setup.md#check-the-rtl-tuner-oscillator)**. The three-position and FSK text sources retain the original test patterns. Use 2, 4 or 8 tones for up to 12 bytes. With the oscillator at 325 MHz a separate Pluto [decoded all three new 192-baud app frames](validation.md#fast-messages-from-the-signed-app) near 1,300 MHz at 576 raw bit/s. Rates of 160 and 192 baud remain experimental. The [earlier diagnostic](validation.md#blinded-325-mhz-byte) needed about 165 s per byte and a 1,300 MHz reference to measure clock drift.

The [multitone release checks](validation.md#multitone-release-checks) passed 1,129 distinct Swift cases and all auxiliary checks. Pluto [confirmed that Stop and Quit interrupted the pattern](validation.md#stopping-a-fast-tuner-update). Both radios reopened and ran WFM together for 60 s with zero indexed gaps or queue drops. Two recording cycles verified all four files.

The [earlier integration check](validation.md#integrated-automation-and-audio-checks) passed 1,111 distinct Swift cases plus auxiliary checks. Both radios streamed for 90 s with no gaps or dropped samples. All four restart recordings verified.

The [Python console](scripting.md) now supports automatic sequences on the selected transmitter. **Stop** terminates a blocked interpreter, cancels waits and stops active transmission. The [live console check](validation.md#python-sequences-on-live-radios) completed two 325 MHz bursts, cancelled a stream and verified consecutive sends in a three-pane workspace. The [OTA tool](hardware-setup.md#ota-validation) accepts a frequency list and repeat count. The [independent RTL measurements](validation.md#automated-ota-measurements) were inconclusive.

The [outdoor FM check](validation.md#outdoor-fm-and-integrated-receiver-checks) recovered music at **107.5 MHz** directly from RTL-SDR I/Q. Use a centered VFO, 1.024 MS/s, 32.8 dB manual gain, automatic bandwidth and **Weak FM**. At 97.4 MHz only noise was reproducible. Neither local signal yielded verified RDS. Two live speaker captures matched the receiver’s own audio envelope at the selected volume. The muted control was silent.

For [adaptive noise reduction](validation.md#weak-fm-noise-reduction) on a noisy live station, enable Weak FM and **Processing → Audio Processing → Noise reduction**. Use 12 dB, −70 dBFS and 0.5 s as a starting point. Weak FM estimates noise in the narrower passband and eases off when the RF envelope stabilizes. Select [Music](validation.md#music-at-1075-mhz) for songs. It [tracks the carrier through fades](validation.md#music-tracking-and-filter-transitions), reduces interference at the receiver center and keeps audio playing through filter changes. Music adds 42.7 ms latency. Level-matched 107.5 MHz vocals sounded clearer with some hiss and flutter remaining. Standard remains the default.

The [I/Q player](recordings-browser.md#tune-across-an-iq-recording) tunes audio across the recorded span. Select a station in the spectrum or enter its frequency. WFM shows stereo lock and RDS for that station. The [three-station check](validation.md#recording-tuner-and-sstv-checks) identified all three Cambridge broadcasts. The dedicated packet and image decoders stay centered. Compare **Weak FM**, **Noise Reduction** and **Music** under **Audio → WFM**. Switching filters discards queued audio while keeping playback position and the selected decoder. Pacing uses monotonic deadlines and accounts for file and DSP time.

**Receiver** and **Transmitter** switch in the selected pane. Use **Add Pane** for a receiver and **Add Transmitter Pane** on Pluto to share its duplex hardware. Columns, Rows and Grid have no fixed pane count. The [three-pane test](validation.md#three-pane-radio-test) put RTL RX, Pluto RX and Pluto TX on screen together. The [receiver workspace](receiver-workspace.md) places **Analysis**, **Processing** and **Decoders** by the dial. Arrow keys and single chevrons move one step. Hold Shift or use the double chevrons for ten. The footer follows the active pane and identifies the monitored receiver. The [window divider](validation.md#header-alignment) spans the title bar, both headers and the workspace.

The packaged app selects an available radio and offers remote input or playback when none is connected. Hardware fixtures are isolated from the app. [Transmitter](duplex-ui.md) now starts in **Continuous** mode with TX off. Preview the source, then press **Start Transmitting** to stream until **Stop / TX Off** or the end of a one-shot source. **Burst** remains available. A [live 2,440 MHz test](validation.md#single-click-transmission) kept RTL-SDR audio running. Independent readback verified maximum attenuation and all four DDS outputs at zero.

The [325 MHz test](validation.md#three-pane-radio-test) used the packaged app and measured the independent RTL speaker output during three Pluto bursts. The inferred carrier was 324,999,399–324,999,425 Hz. The remaining difference is about −1.8 ppm between radios. The test confirmed placement and shutdown. It cannot establish absolute accuracy. No trim was saved.

**Connect Radio…** supports [SoapySDR 0.8](hardware-setup.md#soapysdr) RX and TX. The [plugin hardware check](validation.md#plugin-radio-and-speaker-checks) exercised RTL-SDR and Pluto RX and a 325 MHz Pluto TX burst. Native Pluto supports paired duplex. Under **Settings → RF input**, the selected path and driver readback determine the coverage caption. The native RTL driver can report tuner lock without a numeric frequency range. Auto Q was exercised across the direct/tuner boundary. **Channels** scans saved groups, presets or custom ranges and supports local one-time schedules. [Satellite tracking](receiver-workspace.md#satellite-tracking) predicts passes from a local TLE and updates the receive mixer for Doppler.

The [receiver comparison](receiver-benchmark.md#specialized-receivers) covers ADS-B, 978 MHz UAT, dual-channel marine AIS, VHF airband, tracking and scanning. Live reception and playback share contact lists, offline plots, optional MapKit views and CSV. Live feeds support Beast TCP and NMEA UDP. [Archived traffic](validation.md#traffic-reception) verified both decoders. The local 1090 MHz check yielded no verified frames.

The [carrier verification](validation.md#carrier-frequency-verification) passed all 970 release tests with Hamlib and the offscreen UI. **TX frequency** sets the generated carrier or channel center. At 325 MHz, Auto uses a 325.1 MHz oscillator and −100 kHz I/Q. Preview, generated samples and hardware preflight verified this setting. In a separate 433.820 MHz test, the RTL-SDR measured the 100 kHz correction over the air. The radios still differed by about 1.9 ppm. **LO trim** accepts precise per-receiver corrections from a known reference. The spectrum, waterfall and markers now use the true FFT bin frequencies.

The [previous transmitter verification](validation.md#transmitter-verification) covered 959 release tests. The [continuous TX checks](validation.md#real-pluto-and-rtl-sdr) exercised Stop, end of file and simultaneous RTL-SDR reception. Pluto sustained 60 seconds of concurrent streaming and reception with zero indexed RX gaps or queue drops. At 2,440.1 MHz the local Pluto monitor rose by 28.9 dB at minimum gain. Independent libiio readback verified shutdown. Release streaming kept pace at 2.097152 and 3.072 MS/s, including the board’s 1 Hz rate rounding. Use release for live operation. Debug WFM dropped a buffer during compilation. [Software round trips](validation.md#signal-and-control-checks) verified WFM with RDS, FM Robot 36, AX.25 packets, FSK, OOK and AFSK. Microphone capture was tested with generated samples.

The [hardware matrix](validation.md#integrated-test-results) passed 932 distinct cases. A later recording test exposed stale samples after scripted tuning. Capture now waits for the requested frequency and rate. The [final checks](validation.md#scripted-retunes) passed 895 debug and 906 release cases. Two back-to-back Python console recordings on the live RTL-SDR completed at 97.4 and 107.5 MHz.

**Mode → SSTV** detects Robot 36 and [PD120](sstv-pd120.md) from VIS. The [image test](validation.md#sstv-through-the-receiver) reached line 240 through a mid-frame pane change after separating display updates from I/Q consumption. **Weak FM** uses a narrower channel and weights noisy phase samples. The [97.4 MHz speaker checks](validation.md#weak-fm-listening) showed lower hiss but no consistently intelligible speech at this location. The 19 kHz measurement compares a spectral peak with adjacent frequencies and does not establish station identity.

[Listening through macOS](validation.md#listening-and-tuning) exposed a speaker cutout when adding a second pane. **Audio** now chooses which pane to hear independently of keyboard focus. Tab restores the tuned center, Frequency Manager keeps each row’s edits separate, and **Listen** starts monitoring a scan result.

[Recorded AX.25 traffic](validation.md#recorded-packets-in-the-app) now exercises FM demodulation and the running app. The I/Q player supports AX.25 and stereo SDRangel WAV recordings with embedded `auxi` metadata. [Python and Hamlib](validation.md#python-and-hamlib-in-the-app) checks exposed a short timed capture and an incompatible reply format. The app now counts samples for each scripted recording and accepts a real Hamlib client.

The [test matrix](testing.md#full-test-matrix) combines default and offscreen cases, recorded signals, file exchange and stress tests. Optional hardware stages cover simultaneous reception and recording. A [manually confirmed OTA burst](validation.md#duplex-confirmation-and-return) raised Pluto’s RX monitor by 60.3 dB. Cancellation and completion both restored the stopped receiver at 2,400 MHz after verified shutdown. The independent RTL-SDR result for that burst was inconclusive.

[Recorded broadcasts](wfm-stereo-rds-design.md#recorded-broadcast-results) verified native RDS metadata. Retuning clears station details and stereo lock even during paused playback. A new [offline diagnostic](wfm-stereo-rds-design.md#testing-for-a-repeated-pi) identified a known PI in noisy test mixes that yielded no native groups. [Local RTL-SDR captures](wfm-stereo-rds-design.md#local-field-survey) still yielded no complete groups.

[RTL-SDR and Pluto](validation.md#concurrent-reception-and-recording) passed three hardware control cases and 60 s of simultaneous WFM with serialized RTL-SDR reads on librtlsdr 0.9. Two recording cycles at 3.2 and 3.072 MS/s verified all four files. Earlier builds completed separate two-hour FM and WFM runs with zero indexed gaps or drops.

## Ten-Minute Start

```bash
# Run from the repository root.
git status --short --branch
swift build
swift run ChromaSDRTests
swift run -c release ChromaSDRTests
swift run ChromaSDRProbe --list
scripts/build-app.sh
dist/ChromaSDR.app/Contents/MacOS/ChromaSDR --check-packs
open dist/ChromaSDR.app
```

Before changing anything:

1. Read `AGENTS.md` and `CONTEXT.md`.
2. Read the relevant design note under `docs/` for the area you are touching.
3. Match the test plan to the affected workflows. Check the baseline when diagnosing regressions.
4. Check `git status` and preserve existing work.
5. Use one owner per physical device. The parallel probe needs both radios free.

## Current State

ChromaSDR discovers RTL-SDR and Pluto-compatible USB hardware. It also accepts explicitly configured SoapySDR, rtl_tcp and SpyServer sources and opens local recordings. Each pane starts in Receiver mode. Select **Transmitter** to configure native Pluto, a TX-capable SoapySDR channel or an eligible RTL Oscillator. TX starts off. See the [operating guide](operating.md) and [transmitter controls](duplex-ui.md).

The project is GPLv3. `scripts/release.sh` prepares a guided macOS DMG, corresponding-source tarball and SHA-256 checksums using ad hoc signing. CI checks the Finder layout, ejects the image and tests the copied app. The installer uses Python 3.11+ and pip during packaging. The [release guide](release.md) also covers Developer ID signing and notarization.

### In the app

- Multiple SwiftUI/AppKit panes with independent settings, optional linked tuning, duplicate-device protection and one speaker source. **⌘F** edits the active receiver center. The VFO panel tunes a channel inside the span. A nominal RF range produces a caption. A VFO must remain inside the sampled span.
- **Connect Radio…** supports SoapySDR, rtl_tcp and SpyServer without network scanning. After a failed connection, dropped stream or **Stop**, edit settings and choose **Retry**. **Disconnect** removes the endpoint and selects a free local receiver if available.
- FM, NFM, stereo WFM, AM, DSB, SAM, USB, LSB, and CW demodulation. **Weak FM** next to WFM narrows the RF channel and limits the mono audio bandwidth to improve speech in noise. WAV records the squelched channel before speaker volume and works muted. Configuration changes finalize WAV.
- Native RDS PI/PS/RT/PTY/TA/TP/MS decoding with sync, error and age status. A complete CRC-valid group establishes lock. Retunes clear the displayed station and stereo lock even while I/Q is paused. Switching VFOs preserves each slice’s own decoder history.
- Two-slice VFO operation on one receiver stream with independent tuning/mode/squelch and one selected audio source.
- Gqrx-style S16LE UDP audio output with mono/stereo, bounded queues, and telemetry.
- Default-off RTL-SDR Blog bias-tee control with capability gating and explicit confirmation.
- Opt-in localhost HTTP/JSON control API with bearer-token authentication, port selection (8765 by default, 0 for automatic), active pane and receiving status, and no TX endpoints.
- Per-pane [Hamlib server](receiver-workspace.md#hamlib-control) on loopback for VFO selection, in-span tuning, mode and squelch. No PTT commands.
- `ChromaSDRControlCLI` reads a token from the environment or a file. `tune` moves the receiver center with its slices. `vfo-tune` moves only the selected slice within the current span. `status` reports the transport, available device readback and the spectrum's center, rate, peak and cumulative sample count.
- 1,200 baud AX.25/APRS in the live decoder registry and at the center of I/Q recordings. Two AFSK detectors handle flat and de-emphasized audio. Structured reports include Mic-E, standalone `T#` telemetry and checksum-verified RMC/GGA fixes.
- POCSAG decoding at 512/1200/2400 baud accepts direct 2-FSK in either polarity and the earlier audio FSK input. [Synthetic paging](validation.md#synthetic-paging) covers tone-only, numeric and alphanumeric messages.
- Morse/CW text decoding with configurable tone, threshold, speed range, and Farnsworth spacing.
- DTMF digit and A–D sequence decoding with twist, timing and tone-pair energy checks.
- Motion-triggered raw I/Q clips with bounded pre/post-roll. A separate analyzer checks corrected samples across full blocks and their boundaries, independent of the display FFT history.
- In FM mode, **Radio → NFM · CTCSS / DCS** shows deviation, de-emphasis and tone/code squelch settings for the selected VFO.
- CoreAudio output-device pickers with persisted explicit routes, dynamic System Default, fallback notices, and live/playback route status.
- Selectable 44.1/48/96 kHz audio output with bounded resampling; WAV recording remains 48 kHz.
- Bounded live audio output with played-back completion accounting, pending/drop telemetry, smooth limiting, and asynchronous WAV disk writes.
- **Processing** opens audio controls for high-pass, low-pass, notch, software AGC, I/Q impulse blanking, and opt-in spectral noise reduction. Defaults preserve the previous demodulator output.
- **Processing** also includes I/Q correction for swap, spectral inversion, Q amplitude/phase balance, and DC removal. Raw I/Q capture remains uncorrected.
- Spectrum FFT size/window, exponential averaging, and average/peak-hold/min-hold detector controls.
- Live plots through 4,096 bins use a native bitmap. Larger FFTs and standalone previews use Metal. Both support cursor readout, pointer-centered zoom, drag to pan, bookmark markers and reference overlay in the live workspace. Right-click to tune or set A/B markers. **Markers** shows signed deltas, reference changes and timed display maxima. **Range → Fit Signal** uses the visible bins. Changing devices clears markers and resets scale and zoom. The Canvas fallback shows the trace.
- I/Q-player audio replay with 0.5–4× time scaling, mode, enable/mute, volume, status/RMS, and cleanup on pause/seek/decoder-switch/EOF/close.
- Direct WAV playback with transport, seek, volume/mute, output-device selection, format diagnostics, and EOF drain.
- Unit-aware tuning, per-device LO trim, applied-setting readback where available, and software queue-loss diagnostics. **⌘B** saves the selected VFO’s frequency, mode and squelch plus receiver rate and gain. Bookmark recall and scan results tune that VFO to the requested frequency and keep the other station in span when possible.
- **Scan Band** covers the full receiver span. Clicking a result tunes the selected VFO. **Listen** also starts reception if needed and switches speaker monitoring to that pane. Per-pane energy, interference, channel occupancy and experimental allocation sensing can use a live or Activity Atlas reference.
- **Analysis** opens live RF sensing and Signal Metrics with normalized spectral entropy, flatness, spectral crest, 99% occupied bandwidth, noise floor, and noise-relative occupancy.
- Frequency Manager with named lists, notes, tags, bandwidth metadata, search and validated JSON import/export. **Apply to Active Pane** tunes the edited values once. **Save Changes** updates the stored entry.
- **Save History** stores one local spectrum per second. Activity Atlas keeps the latest 180 traces across panes and compares compatible grids.
- **⇧⌘I** toggles full-span I/Q capture and **⇧⌘R** toggles WAV recording for the selected VFO. **⇧⌘C** arms a [one-shot clip](receiver-workspace.md#record) or cancels it. Clips use the corrected I/Q path. The first qualifying block anchors 50 ms of history and 200 ms from its start, each rounded up to a whole sample. A gap resets history before triggering or aborts an active clip.
- [Receiver Diagnostics](receiver-workspace.md#inspect) measures processed I/Q against nominal rate. On RTL-SDR and Pluto, **Slow RX** appears below 80% and clears at 90%. Rate changes remain manual.
- RTL-SDR diagnostics flag sustained low sample diversity or a repeating 1,880-pair pattern. The advisories leave reception running. A separate transport guard stops a confirmed stale stream.
- Stopping I/Q capture detaches the active file before the recorder writes its sidecar. Late sample buffers can no longer append to the closing file.
- Capture format selection supports native `.iq`, single-capture SigMF (`ci8`/`ci16_le`/`cf32_le`) and stereo WAV-IQ. Open or drop either half of a `.sigmf-data` and `.sigmf-meta` pair. Older ChromaSDR `.sigmf` files remain readable with their original sidecars.
- **Recordings** lists datasets newest first with filtering by type, frequency, mode and filename. WAV audio opens paused from the library, file picker or drop. **Play WAV** starts the last saved WAV immediately.
- **Mode → SSTV** feeds a centered FM-data discriminator to a separate decoder queue. Live and playback views show a progressive preview, 320×240 Robot 36 or 640×496 PD120 frames and PNG export.
- On 20 and 30.72 MS/s files, the player shows SSID, BSSID, channel, rate, length, carrier offset and, for enough usable symbols, sampling clock offset for FCS-valid unprotected 802.11a/g beacons and probes.
- [Python console](scripting.md) with examples, output, tuning, sample rate, I/Q capture and transmit sequences. [Timed I/Q capture](receiver-workspace.md#record) saves 0.1–60 s of contiguous samples and cancels on a gap, retune or stall.
- **Transmitter** (⌃⌘T) on an I/Q device offers cable and antenna settings, waveform presets, hardware readback, local tone comparison and TX-off reporting. Choose continuous output or a burst. AM, USB, LSB, DSB, NFM and WFM accept generated audio, microphone input or a local audio file. WFM can include RDS. I/Q recordings, CW, RTTY, AX.25 packets, binary data, Robot 36 and PD120 images can play once or loop. **Save WAV…** writes a single SSTV frame for offline use. Open the WAV, choose **Decode SSTV…** and use **Save PNG…** or **Next Image**. ⌃⌘R returns the pane to Receiver.

### Library capabilities

- [Weak FM](wfm-stereo-rds-design.md#weak-fm) adds a 58 kHz half-bandwidth filter, confidence-weighted FM demodulation, 5 kHz mono output and a two-second 19 kHz peak measurement. Controlled speech-band improvement reached 4.69 dB in a recorded broadcast mixed with local interference. Keep the full WFM bandwidth for strong stations.
- Generic OFDM framing, FFT, pilot correction, and soft demapping accept indexed input.
- Device-neutral audio DSP, I/Q correction, configurable spectrum analysis, and signal-statistics cores with deterministic tests.
- OFDMA demaps disjoint caller-specified allocations and recovers heuristic contiguous allocations with modulation/confidence/power estimates. It is not a standards scheduler.
- Remote rtl_tcp uses the upstream packed 5-byte command protocol, 12-byte dongle header, bounded indexed IQ streaming, reconnect, and applied-settings readback.
- RTL-SDR uses synchronous reads with [librtlsdr 0.9](validation.md#concurrent-reception-and-recording) to avoid crashes during cancellation on macOS. A failed synchronous read clears the configuration and allows a restart. Other versions use queued transfers when both asynchronous entry points exist. A negative asynchronous read status requires reopening the device. Both paths stop on confirmed [1,880-sample replay](validation.md#rtl-sdr-sample-repetition). No automatic USB reset occurs.
- Pluto checks each waveform and its current configuration before streaming or sending a burst. A process lease, watchdog and synchronous TX-off guard the active session.
- Pluto shutdown cancels a blocked RX read and waits for the current block copy before freeing the stream and shared context. All concurrent stop callers receive the same cleanup report.
- `DuplexPolicy.antenna` allows zero external attenuation and limits gain and peak to −30 dB and −20 dBFS. Its 0.25 s limit applies to a burst or one stream buffer. The cable path needs at least 30 dB external attenuation.

## Verification Evidence

See [current checks](#current-checks) and the [validation log](validation.md) for recent results. The following runs record earlier development milestones.

- [RTL Oscillator pack and generic radio checks](validation.md#rtl-oscillator-pack-and-generic-radio-checks) passed 1,096 debug cases before the last reservation changes, 32 focused debug executions afterwards and 1,149 distinct release cases. The signed app received all three short 915 MHz frames at 32 baud, including two consecutive frames in one timed burst. An RTL-SDR also ran the listener at 2.048 MS/s. A signed build without the oscillator bundle received RTL and kept Pluto TX available. The final hardware soak reported no gaps or drops on either radio.

- The [multi-frequency checks](validation.md#fundamental-text-on-other-carriers) passed 1,091 debug cases before the final interference adjustment, all 24 focused debug cases on the final build and 1,144 distinct release cases including hardware. Both radios ran together for 60.004 seconds with zero indexed gaps or drops. Four recordings verified.

- The [continuous text and Settings checks](validation.md#settings-and-installed-tools) passed 1,089 debug cases and 1,142 distinct release cases with the Peak Meter fixture. Both radios streamed for 60 seconds and four recordings verified.

- [Pack and display checks](validation.md#feature-packs-and-live-memory) passed 1,082 debug cases, 1,135 distinct release cases and the auxiliary checks after the NFM optimization. Both radios streamed WFM concurrently for 60 seconds without indexed gaps or queue drops. All four recordings verified. The signed app opened each pack. A separately signed copy with no modules received and retuned.

- The [Music and recording checks](validation.md#music-and-recording-release-checks) passed 1,097 distinct Swift cases with hardware, then 1,093 without hardware after the final WAV preview fix. The physical RTL-SDR and Pluto ran WFM together for 60.002 s. The [two-channel stress harness](multi-device-design.md#two-channels-per-radio) now supports both radios in one process. The final FM and WFM run completed two 75 s cycles on each radio with all 42,631 host buffers processed by both channels of their respective radios. The Mac speaker check confirmed a live rhythm and vocals at 107.5 MHz. The matched playback test still showed audible hiss.

- The [Weak FM release checks](validation.md#final-release-checks) passed **1,085 distinct Swift cases**, including all three WFM denoising cases. The packaged player and live receiver both ran through the Mac speakers. Two radios streamed concurrently for 45.004 s and stopped without queue drops or indexed gaps. The signed bundle is in `dist/ChromaSDR.app`.

- The [December 21 integration checks](validation.md#outdoor-fm-and-integrated-receiver-checks) passed **1,027/1,027** debug cases and **1,077 distinct** release cases. Both receivers streamed together for 130.007 s with zero indexed gaps or queue drops. The signed app was also exercised with no accessible USB radios, a real rtl_tcp server, SoapySDR plugins and recorded broadcasts. Native Pluto RX normalization now follows its 12-bit scan format. Recheck thresholds saved against the previous scale.

- [Prior release verification](validation.md#release-verification) passed **1,013/1,013** with Hamlib, offscreen UI and archived traffic inputs. A separate 90-second WFM run on both radios reported zero host drops or indexed gaps. In the [native app](validation.md#playback-and-multi-device-regression-checks), opening a recording with Return and dismissing the plot and player with Escape worked while both receivers ran. The file panel and player use separate AppKit sheets. The final bundle passed signature verification.

- The [workspace checks](validation.md#workspace-verification) passed **913/913** debug and **914/914** release cases with offscreen UI enabled. All three physical control tests passed. Both radios stopped cleanly after 30.0015 s of concurrent WFM with zero indexed drops or gaps. [Live app checks](validation.md#keyboard-tuning) verified active-pane arrow tuning, per-pane step retention, single-pane mode switching and explicit split layouts. Both radios displayed live signal metrics.

- The [release matrix](validation.md#integrated-test-results) passed **932 distinct Swift cases** and all auxiliary checks. Both physical radios sustained 30.006 s of WFM overlap with zero reported gaps or dropped samples. Scripted I/Q now [waits for matching samples after a retune](validation.md#scripted-retunes), then rejects breaks in continuity.
- The rigctl in-flight timeout test now starts its timer after the command handler enters. It checks the timeout reply, disconnect, cancellation and exactly one timeout. The timeout, idle and stop cases passed 192 concurrent debug repetitions in total. The public server timeout is unchanged.
- The [previous build](validation.md#regression-checks) passed **901/901** default release cases. Debug and release each passed **910/910** with offscreen UI enabled. In [live speaker checks](validation.md#listening-and-tuning), RTL-SDR speech continued while adding and tuning Pluto. **Listen** recovered speech from a 107.5005 MHz scan hit. A 107.525 MHz draft tuned once while its saved bookmark remained at 107.5 MHz.
- The [earlier integrated build](validation.md#software-and-packaging) passed **891/891** default tests and all eight offscreen UI cases in debug. The release matrix passed **926 distinct Swift cases** including Hamlib, recorded signals and both radios, plus all auxiliary checks.
- In a [local release rehearsal](validation.md#software-and-packaging) at `4101420`, the app ZIP and source tarball passed checksum checks. The extracted app passed signature verification and recorded and replayed a second VFO’s audio.
- [Concurrent WFM](validation.md#concurrent-reception-and-recording) ran for 120.001 s before the RTL-SDR driver change and 60.002 s afterward with zero indexed gaps or drops and clean stops. Neither radio reported a pilot, stereo lock or RDS groups. The repaired parallel probe returned ten frames from each radio.
- [RTL-SDR retune checks](validation.md#concurrent-reception-and-recording) exposed intermittent HTTP 422 errors and libusb crashes on librtlsdr 0.9. Serialized reads passed 16/16 probe and retune sequences and 3/3 dual-radio control cases. At 3.2 MS/s on RTL-SDR and 3.072 MS/s on Pluto, two simultaneous recording cycles verified 62,570,496 complex samples in four files.
- [App checks](validation.md#python-and-hamlib-in-the-app) verified four 500 ms Python captures across the simulator, RTL-SDR and Pluto. Hamlib 4.7.2 tuned VFO B and changed mode and squelch without moving the receiver center. The focused rigctld tests passed 20/20.
- [Speaker and UDP checks](validation.md#live-audio-and-udp) used real WFM at 107.5 MHz. Low-rate reception had zero reported speaker drops at 48 and 96 kHz after the queue fix. A loopback listener received all 2,436 packets while speaker monitoring was muted.
- [Live receiver checks](validation.md#markers-history-and-capture) covered signed marker differences, Activity Atlas, `ci8` SigMF playback and an exact 256,000-sample clip at 1.024 MS/s. The [RTL-SDR stream check](validation.md#rtl-sdr-sample-repetition) rejected all 14 stale native files and accepted all seven fresh files after recovery.
- [Pluto RX monitoring](validation.md#duplex-lab-on-pluto) measured +57.0 and +58.9 dB near 1.5001 GHz. A [later trial](validation.md#pluto-tone-with-an-offset-rtl-sdr-monitor) measured +59.3 dB locally and +2.75 dB on the external recording, below the 10 dB threshold. The [earlier tone](validation.md#duplex-confirmation-and-return) measured +60.3 dB locally with no clear beat on the RTL-SDR speaker stream. Independent post-burst reads showed −89.75 dB gain and four disabled DDS channels.
- [Manual checks](validation.md#tuning-and-playback) covered keyboard and spectrum tuning, offset VFO recall, expanded scan results, I/Q and WAV capture, search and playback.
- The [loopback replay server](../scripts/rds-gui-replay.py) supplied recorded BBC Camb I/Q to the [running app](validation.md#recorded-broadcast-in-the-app). The pane showed stereo and full RadioText. Tuning away cleared the metadata and returning restored it. Disconnect restored the simulator and reset RDS, scale and zoom.
- With [both radios active](validation.md#live-receivers), stepping Pluto left the RTL-SDR tuned and both panes reported zero queue loss. Separate release tests passed 3/3 hardware Control API cases and 30.008 s of simultaneous WFM with zero indexed gaps or drops. Neither radio locked to stereo or decoded an RDS group.
- [Cambridge broadcast replay](wfm-stereo-rds-design.md#recorded-broadcast-results) recovered all 227 groups in 20 s, including PI `C41A`, PS `BBC Camb`, full RadioText and a traffic announcement change. A 3.6 MS/s recording yielded 39 BBC Camb, 38 Cam FM and 39 Radio 1 groups. One Cam FM group needed repair.
- The [repeated PI diagnostic](wfm-stereo-rds-design.md#testing-for-a-repeated-pi) passed six self-tests. In 20 s offline mixes it proposed `C41A` when the Cambridge recording was 4, 7, 10 or 13 dB above local background power. Native WFM recovered zero groups at +4, +7 and +10 dB, 11 at +13 dB and 158 at +16 dB. At +16 dB, app playback showed `C41A`, `BBC Camb` and repaired group and block counts. The diagnostic never marks metadata as verified.
- [Paced rtl_tcp replay](wfm-stereo-rds-design.md#paced-rtl_tcp-replay) delivered the 20 s recording through the app twice with 227 groups and zero block errors per run. After a VFO switch, one 8 ms block restored the still-tuned slice’s history. Retuning the slice cleared it. A late block at the old sample rate left the display clear.
- [Accelerated replay](wfm-stereo-rds-design.md#accelerated-replay-with-a-tuning-offset) processed two hours of repeated broadcast MPX at +1 kHz offset. All 360 checkpoints passed with 81,720 complete groups and one block error at each of the 359 joins.
- The first [dual-radio run](validation.md#two-hours-of-simultaneous-fm) overlapped for 7,200.005 s with FM and FFT processing. RTL-SDR delivered 99.398% of 2.048 MS/s and Pluto 99.848% of 2.097152 MS/s. All 244 reports showed zero indexed gaps or drops and 48 kHz audio counts within one frame of the expected totals for the samples received.
- The [WFM run](validation.md#two-hours-of-simultaneous-wfm) used the queued receiver code from `94b1620` for 7,200.003 s of overlap. RTL-SDR at 107.5 MHz delivered 100.0002% of nominal and Pluto at 2.4 GHz delivered 99.6823%. All 244 reports were within one audio frame of the expected totals with zero indexed gaps or drops. Both stopped cleanly. Neither reported stereo lock or a complete RDS group.
- The `e27ff04` release build passed 3/3 [live control cases](validation.md#physical-retune-and-shutdown-checks) covering LO and rate changes, VFO-only tuning and two independent panes. A separate dual WFM run overlapped for 60.003623 s and processed 122,945,536 RTL and 126,025,728 Pluto complex samples with zero indexed gaps or drops. Neither receiver reported stereo lock or RDS groups. Both stopped cleanly.
- On an earlier isolated build, [retune and queue checks](validation.md#retune-boundaries) passed 312/312 repeated cases in both debug and release. Pluto replaces its native stream on a retune. RTL waits for reads and flushes its USB FIFO. Both mark the first restarted block while preserving host sample indices. DSP-only edits keep reception running.
- Earlier [RTL-SDR USB timing](validation.md#rtl-sdr-usb-read-comparison) improved from 99.6691% to 99.9988% of nominal on a fixed-count native test. With queued reads, a two-slice run delivered 1,980/1,980 buffers to each slice with zero indexed gaps or drops.
- [Pluto queue pressure](validation.md#pluto-queue-pressure-and-recovery) caused two missing host blocks on an earlier WFM attempt. Increasing queue depth eliminated losses during three controlled 320 ms pauses. A 600 ms pause still caused a discontinuity.
- A [monitored zero-I/Q burst](validation.md#rx-monitor-shutdown-regression) exposed concurrent RX stream destruction and block access. After the fix, an authorized 100 ms burst at 2.4 GHz completed with verified shutdown. Readback showed −89.75 dB TX gain and all four DDS outputs at zero. RF power and leakage were unmeasured.
- [I/Q exchange](interchange-validation.md) passed 5/5 independent file round trips. The SigMF reference library verified all three payloads byte for byte. libsndfile verified float32 WAV exactly and PCM16 within one quantization step.
- [Native recording checks](recording-ui-validation.md) verified capture directories, simulator clips, native I/Q, 48 kHz WAV and independent player state. The offscreen Control API check validated port entry and listener controls.
- [WA8LMF replay](ax25-validation.md) recovered 1,003 FCS-valid frames on discriminator audio and 966 on a de-emphasized track with overlapping traffic. The mobile track yielded 100 distinct frames. All nine recorded DTMF cues decoded without a false digit during speech.
- [Recorded satellite I/Q](validation.md#recorded-packets-in-the-app) yielded all eight Dire Wolf reference packets through both the receiver and I/Q player. The app also decoded two positions and a telemetry packet per loop of an eight-second excerpt over rtl_tcp.
- [Robot 36 replay](sstv-validation.md) passed 3/3 cases. Archived ISS and ARISSat-1 audio each yielded one 320×240 image. Full-frame RGB correlations were 0.6576 and 0.8705 respectively, with visible interference on the ISS image. The generated chart scored 0.9448. The incomplete recording yielded no image.
- [Motion replay](motion-validation.md) passed 3/3 cases with optical evidence around all 16 trigger times, four idle controls and 16 sample-exact native I/Q file round-trips. An armed receiver returned the first four clips in each take before hitting its limit.
- Earlier Control API hardware checks passed all 32 executions across individual and concurrent runs with default trim, +10 ppm, −10 ppm and unchanged defaults on relaunch. A packaged-app Accessibility check verified listener controls, port validation, token masking and HTTP 401 for unauthenticated requests.
- The [validation log](validation.md) records exact commands, focused filters, hardware measurements and earlier checkpoints. Hosted CI and a public release remain unverified.

## Architecture Map

| Area | Path | Notes |
|---|---|---|
| Core models | `Sources/ChromaSDRCore/Models.swift` | IQ/configuration/spectrum/audio types, continuity, frequency units. |
| Device protocol | `Sources/ChromaSDRCore/SDRDevice.swift` | Receive interface, async error/readback, optional bias-tee control. |
| Spectrum/demod | `Sources/ChromaSDRCore/DSP/` | Accelerate FFT, polyphase/CIC resampling, analog/SAM/DSB demodulation. |
| Fundamental text | `Sources/RTLOscillatorPack/Fundamental*.swift`, `Sources/RTLOscillatorPack/RTLOscillatorSheet.swift` | PLL tone grids, reference tracking or direct detection, soft 32-FSK, CRC and receiver selection by capabilities. |
| WFM/RDS | `Sources/ChromaSDRCore/DSP/WFM/`, `DSP/RDS/` | Stereo pilot/L−R recovery and native RDS groups/metadata. |
| VFO | `Sources/ChromaSDRCore/VFO.swift`, `DSP/VFODemodulatorBank.swift` | Slice model, capacity, NCO translation, independent demodulators. |
| Audio output | `Sources/ChromaSDRFeatures/AudioOutput.swift`, `AudioDeviceCatalog.swift` | Bounded AVAudioEngine scheduling, CoreAudio routing, status/drop telemetry. |
| UDP audio | `Sources/ChromaSDRFeatures/UDPAudioSink.swift` | Bounded S16LE mono/stereo UDP streaming. |
| NFM | `Sources/ChromaSDRCore/DSP/CTCSS.swift` | Deviation/de-emphasis, CTCSS/DCS decode and squelch. |
| WAV | `Sources/ChromaSDRFeatures/AudioRecorder.swift`, `AudioRecordingWriter.swift`, `WAVPlayback.swift` | Async pre-volume recording and direct playback. |
| Recording library | `Sources/ChromaSDRFeatures/RecordingLibrary.swift`, `Sources/ChromaSDRApp/RecordingBrowser.swift` | Background metadata reads, search and player selection. |
| Interchange | `Sources/ChromaSDRFeatures/SigMF/` | SigMF and stereo WAV-IQ read/write. |
| RF sensing | `Sources/ChromaSDRCore/DSP/Sensing/` | Energy, interference, channel occupancy. |
| OFDM | `Sources/ChromaSDRCore/DSP/OFDM/` | Generic OFDM, OFDMA recovery/demapping, legacy Wi-Fi. |
| SSTV | `Sources/ChromaSDRCore/DSP/SSTV/` | VIS mode detection, Robot 36 and PD120 sync, drift correction and paired-row color. |
| Duplex policy | `Sources/ChromaSDRCore/Duplex/` | Waveform checks, physical limits and status. |
| Hardware | `Sources/ChromaSDRHardware/` | Local and remote devices, stream state and I/Q conversion. |
| Plugin radios | `Sources/ChromaSDRHardware/SoapySDR.swift`, `SoapyTransmitter.swift`, `Sources/CSoapyABI/` | SoapySDR 0.8 RX and TX, antenna, rate and range discovery. |
| Traffic | `Sources/ChromaSDRCore/DSP/ADSB/`, `DSP/AIS/`, `ChromaSDRApp/TrafficPlot.swift` | Verified messages, position and metadata tracking, offline plots. |
| Group scans | `ChromaSDRFeatures/ChannelScan.swift`, `ChromaSDRApp/ChannelScanner.swift` | Presets and saved lists, fresh FFT activity hold and retune lifecycle. |
| Developer fixtures | `Sources/ChromaSDRFixtures/` | Deterministic receivers and test transmitter for tests and probes. Excluded from the app. |
| RTL-SDR | `Sources/ChromaSDRHardware/RTLSDR.swift`, `RTLAsyncTransfer.swift` | Native queued reads, cancellation, retuning and synchronous fallback. |
| Pluto TX/RX | `Sources/ChromaSDRHardware/Pluto.swift`, `PlutoDuplex.swift` | Shared libiio context, RX block lifetime, refillable TX buffers, bursts, watchdog and TX-off. |
| Remote | `Sources/ChromaSDRHardware/Remote/RTLTCP.swift` | Explicit rtl_tcp client and protocol codec. |
| SpyServer | `Sources/ChromaSDRHardware/Remote/SpyServer.swift` | SpyServer handshake, settings, and IQ streaming. |
| RF features | `Sources/ChromaSDRFeatures/` | Scanning, detection, bookmarks, history, WAV, PNG, IQ capture/playback. |
| Python | `Sources/ChromaSDRScripting/` | Dynamically loaded runtime and command model. |
| App | `Sources/ChromaSDRApp/` | Workspace, sessions, panes, renderer, audio, duplex UI, shared models and pack interfaces. |
| Native tools | `Sources/ChromaSDRApp/NativeTools.swift`, `Examples/PeakMeter/` | Installed API 1 spectrum tools, loaded on demand. |
| Pack host | `Sources/ChromaSDRHost/`, `Sources/*Pack/` | Signed bundle entry point and seven loadable packs. |
| Static registry | `Sources/ChromaSDRBuiltins/` | Same pack factories for tests and SwiftPM. |
| Launcher | `Sources/ChromaSDRLauncher/main.swift` | Starts the SwiftUI app in the `ChromaSDR` executable. |
| Probes/stress | `Sources/ChromaSDRProbe/`, `Sources/ChromaSDRDuplexProbe/`, `Sources/ChromaSDRStress/`, `Sources/ChromaSDRAudioProbe/` | CLI discovery, live TX/audio validation, repeatable load tests. |
| Tests | `Sources/ChromaSDRTests/` | Dependency-free executable runner; register suites in `Main.swift`. |

Producers index samples before bounded queues. The detached session worker forwards samples to recorders, DSP and decoders. `ReceiverSpectrum` observes `SpectrumDisplay` separately so steady FFT and WFM updates can refresh the plot without rebuilding unrelated controls. Scans own a separate session until restoration or shutdown. The [architecture diagram](architecture.md) covers live, playback, remote and duplex routing.

Multi-device rules live in `ReceiverWorkspace`; each `ReceiverSession` owns its device/DSP/scan/capture state. Do not add global mutable device/DSP state to the workspace.

## Safety and Product Boundaries

- Transmission is off by default. Support manual sends and operator-started automation through Python. A script uses the selected transmitter, with the same device checks, waveform validation and shutdown path.
- Keep the bounded non-cyclic buffers, attenuation and power caps, stall and burst watchdogs, and TX-off on stop, error, disconnect, cancel and quit. Verify changes to the experimental RTL oscillator on a separate receiver. Record the observed harmonic and distinguish driver acknowledgement from measured RF shutdown.
- The [duplex probe](hardware-setup.md#transmitter) requires one matching Pluto and an explicit cable or antenna setup with the actual external attenuation. Both probe actions check the hardware identity before using the radio and require verified shutdown for success.
- Python scripts are trusted local code with full user privileges. Stop must terminate the active interpreter and cancel its pending radio operations.
- Never claim physical RF validation without a live device.
- ChromaSDR is GPLv3; review license compatibility before adding third-party code. The OFDM design cites gr-ieee802-11 for algorithm study only.

## Known Risks and Limits

- The pack ABI depends on the matching Swift host. Build and sign the entire bundle together. Pack selection preserves services used by core workflows such as traffic playback.
- Memory varies with the display, window size, loaded views, FFT size and pane count. Measure physical footprint and RSS separately. Recheck large FFTs and multiple receivers after renderer changes.
- **RTL oscillator** leakage has uncalibrated power and range. The fastest settings depend on the extended librtlsdr 0.9 ABI, the oscillator frequency and USB timing. Both weak symbols and missed tuning deadlines occurred. The [325 MHz listener](325mhz.md) uses a clock estimate and tone spacing tested on one radio pair. Missed frames leave the transcript unchanged. The separate slotted byte diagnostic uses known boundaries. Repeat on a second pair before generalizing the rate or calibration.
- **RTL-SDR throughput** on librtlsdr 0.9 reached 99.47% of nominal in a five-second two-slice run at 3.2 MS/s with serialized reads. The [two-hour WFM run](validation.md#two-hours-of-simultaneous-wfm) used queued reads on an earlier build.
- **Pluto throughput** was [6.185 MS/s at 30.72 MS/s](validation.md#pluto-sample-delivery) with zero host queue loss. **Slow RX** cleared at 3.072 MS/s. The packaged app then ran both radios in FM for over a minute through a device refresh. Pluto showed 100.0% of nominal and RTL-SDR 99.3%, with no new gaps or drops.
- **Pluto RX** can emit a [libiio warning](validation.md#physical-retune-and-shutdown-checks) when stopped immediately after restoring gain. All 16 diagnostic stops cleared readback and allowed the next open. The integrated control and WFM runs finished cleanly.
- **Pluto TX** accepts firmware v0.38/v0.39 plus suffixes. RX self-monitor readings include internal coupling. External power, long-duration TX and physical fault handling remain unverified. Software cannot prove TX-off after SIGKILL or power, USB or firmware failure.
- **Python** runs trusted local code. Stop kills the worker process group. A script can start a separate session outside that group. Scripts still have the user’s file and network access.
- **SSTV** replay covers direct WAV audio and archived receiver audio remodulated into synthetic FM I/Q. Local RF reception remains unverified. Four consecutive lost syncs or a damaged final separator can prevent completion.
- **Wi-Fi** has deterministic fixture coverage. Check the clock fit on real captures. Dense input can slow playback.
- **Receiver DSP:** audio AGC/blanking and I/Q correction are synthetic-test validated but not yet calibrated on captured real-world impairments. AGC can pump; the blanker is absolute-threshold and should stay above the carrier.
- **Audio output** was audible through macOS system loopback on live RTL-SDR input. Acoustic SPL, alternate-device hot-switching and sustained speaker monitoring remain unmeasured.
- **Continuity** counters cover host queues from indexing to the DSP consumer. The [hardware measurements](validation.md) do not establish loss inside an ADC, USB transport, driver or speaker path. Display snapshots may coalesce without dropping decoder buffers.
- **I/Q files** verify SHA-256 for native and WAV-IQ files or SHA-512 for SigMF after a full read from zero when the digest exists. A nonzero seek skips that check. Native and WAV-IQ gap indexes hold up to 4,096 positions. Use streaming playback for long captures.
- **Remote** reception used a real RTL-SDR through an upstream rtl_tcp server on loopback. SpyServer has loopback protocol tests. Network-distance validation requires an external endpoint.
- **NFM** CTCSS/DCS checks use deterministic fixtures. Real RF tone and code capture remains unverified.
- **Interchange** covers one complex SigMF channel at a fixed center. Extract archives before opening. WAV-IQ requires a ChromaSDR JSON sidecar or a supported SDRangel `auxi` header. The writer finalizes complete blocks before the RIFF size limit. Audio WAV sidecars must match the header.
- **WFM/RDS** metadata was verified on recorded broadcasts. The [2026-12-18 local survey](wfm-stereo-rds-design.md#local-field-survey) tested 421 frequencies at three gain settings in 47 recordings (156.784 s). A follow-up added 22 usable recordings (548.7168 s) and independent error correction. Neither survey yielded a complete group. Local PI, PS and RadioText remain unverified.
- **Two-slice VFO** processing is throughput-limited in debug builds. Use an optimized build for live tests. The stress harness measures demodulation and excludes speaker scheduling.
- **UDP/bias tee:** loopback UDP and control state are validated; no external-network UDP receiver or physical bias-tee voltage test has run.
- **Control API** readback reflects the last values the adapter reported. On this Pluto, [LO trim checks](validation.md#lo-trim-and-device-rounding) showed up to 2 Hz of LO rounding and 1 Hz of sample-rate rounding. After tuning, poll `status` for a matching `spectrum` and advancing `sampleCount`. The first matching snapshot can arrive after the command returns. A pane or device change during a command can return HTTP 409 after the original receiver has applied the change.
- **Packet and tone replay** covers archived satellite I/Q and remodulated audio. The DTMF cues came from disc production. Local AX.25 reception and off-air DTMF remain unverified.
- **Motion clips** respond to changes in RF power, including transmitters and interference. The optical references establish movement around trigger times in recorded radar scenes. Coverage of all movement and local RF performance remain unmeasured.
- **UI** checks include [offscreen pane, spectrum and recording tests](recording-ui-validation.md) and the Control API sheet. The offscreen tests use silent renderers and need no Accessibility permission. The packaged Control API script uses macOS Accessibility. Physical device hot-swapping remains unverified.
- **Hardware coverage** depends on driver metadata. Physical antenna cabling cannot be inferred from USB. The tested RTL reported a 28.8 MHz ADC clock and the tested Pluto reported 325–3800 MHz for RX and TX. RTL gain is discrete and bandwidth readback may be unavailable. SoapyRTLSDR and SoapyPlutoSDR have live RX coverage. SoapyPlutoSDR also has transmitted carrier evidence. The reported 70–6000 MHz range for the plugin exceeds the native board’s reported span.
- [Release packaging](release.md) uses ad hoc signing by default. Check the hosted workflow and test the DMG on a clean Mac for each release.

## Next Work Queue

1. Compare live PI, PS and RadioText against an independent receiver on a stronger known RDS carrier. Use the [weak RDS benchmark](wfm-stereo-rds-design.md#weak-signal-recovery) as the recorded reference. Check local AX.25/APRS, DTMF, Morse and POCSAG signals and compare local moving and stationary scenes with independent timing.
2. Measure TX output and absolute frequency with a calibrated reference. For fundamental text, test the 325 MHz reference and the 915/920 MHz direct detector across radio pairs and coupling paths, measure false accepts in longer quiet captures and packet loss over multiple message lengths, and repeat the fast frame tests across USB setups. Test sustained duplex, additional SoapySDR hardware and physical fault handling. Compare local ADS-B and AIS reception to independent decoders where suitable signals exist.
3. Validate sustained speaker monitoring, long captures, highest-rate operation, unplug/reconnect during recording, UDP across a network and bias-tee voltage.
4. Verify Robot 36 and PD120 from live or archived RF I/Q. Test legacy OFDM with recorded impairment cases and measure full-player throughput.
5. Verify hosted CI, published GitHub artifacts and a clean-machine install when releasing. Developer ID and notarization are optional.

## Commands

```bash
# Build and verify
swift build
swift run ChromaSDRTests
swift build -c release
swift run -c release ChromaSDRTests
scripts/verify.sh

# Full release matrix with offscreen UI, downloaded recordings and optional hardware
scripts/test-matrix.sh
scripts/test-matrix.sh --bin-dir .build/release --hardware 30

# Focused tests
uv run --python 3.12 --with numpy python -B scripts/rtl_lo_direct.py --self-test
CHROMASDR_TEST_FILTER=pluto swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='RTL async' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='audio output' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='duplex lab' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='duplex lab UI' swift run ChromaSDRTests
scripts/ota-validation.sh --self-test
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='RTL oscillator' swift run -c release ChromaSDRTests
uv run --python 3.12 --with numpy python scripts/rtl-lo-check.py --self-test
uv run --python 3.12 --with numpy python -B scripts/rtl_lo_fundamental.py --self-test
CHROMASDR_TEST_FILTER=rtl_tcp swift run ChromaSDRTests
CHROMASDR_TEST_FILTER=OFDMA swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='control API' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER=rigctl swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='control API UI' swift run ChromaSDRTests
CHROMASDR_CONTROL_HARDWARE=both CHROMASDR_TEST_FILTER='control API hardware' swift run -c release ChromaSDRTests

# Recorded broadcasts and accelerated two-hour MPX replay
CHROMASDR_RDS_SUSTAINED=1 scripts/rds-broadcast.sh --wideband
CHROMASDR_TEST_FILTER='receiver hides stale' swift run -c release ChromaSDRTests
uv run --python 3.12 scripts/rds-weak-pi.py --self-test

# Connect Radio → rtl_tcp, 127.0.0.1, printed port, 96 MHz, 2.048 MS/s, 0 ppm, WFM
uv run --python 3.12 scripts/rds-gui-replay.py

# Recorded AX.25/APRS traffic, DTMF calibration cues and radar scenes
scripts/ax25-broadcast.sh  # optional argument /path/to/TNC_Test_2.iso
scripts/ax25-iq.sh  # optional argument /path/to/no84.zip
uv run --python 3.12 scripts/rds-gui-replay.py --no84 /path/to/no84.wav --port 0
uv run --python 3.12 scripts/rds-gui-replay.py --pocsag 1200 --port 0
scripts/motion-replay.sh

# SigMF reference library and libsndfile
uv run --no-cache --python 3.12 scripts/interchange-replay.py

# Robot 36 satellite recordings and reference images
scripts/sstv-replay.sh  # optional argument /path/to/originals

# Two hours on both physical receivers, with both devices free
swift build -c release --product ChromaSDRTests
CHROMASDR_TEST_FILTER='radio soak hardware' CHROMASDR_SOAK_SECONDS=7200 \
  CHROMASDR_SOAK_RTL_HZ=107500000 caffeinate -i .build/release/ChromaSDRTests

# Repeat for two hours with WFM, stereo and RDS status on both
CHROMASDR_TEST_FILTER='radio soak hardware' CHROMASDR_SOAK_SECONDS=7200 \
  CHROMASDR_SOAK_MODE=wfm CHROMASDR_SOAK_RTL_HZ=107500000 caffeinate -i .build/release/ChromaSDRTests

# Run/build app
swift run ChromaSDR
scripts/build-app.sh
plutil -lint dist/ChromaSDR.app/Contents/Info.plist
codesign --verify --strict dist/ChromaSDR.app
swift scripts/control-ui-smoke.swift --run  # requires existing macOS Accessibility permission
open dist/ChromaSDR.app

# Open-source release preparation (no Apple credentials)
scripts/release.sh --version "$(cat VERSION)" --dry-run
scripts/release.sh --version "$(cat VERSION)"

# Stress and recording validation
CHROMASDR_TEST_FILTER='recording library' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='frequency manager' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='receiver UI' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='spectrum UI' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='recording UI' swift run ChromaSDRTests
scripts/stress.sh --seconds 1 --sessions 2 --cycles 2 --record-dir /tmp/chromasdr-stress-final

# Hardware discovery and probes
swift run ChromaSDRProbe --list
swift run ChromaSDRProbe --device simulator --frequency 100000000 --rate 2048000
swift run ChromaSDRProbe --device rtlsdr --frequency 100000000 --rate 2048000 --frames 4
swift run ChromaSDRProbe --device pluto --frequency 2400000000 --rate 30720000 --frames 4
swift run ChromaSDRProbe --remote 127.0.0.1:1234 --frequency 100000000 --rate 2048000
swift run ChromaSDRProbe --parallel --seconds 3 --frames 4

# Preflight on the antenna setup, no external pad
swift run -c release ChromaSDRDuplexProbe --preflight --antenna \
  --attenuation -89.75 --waveform silence --duration 0.1

# Audio output validation
scripts/audio-probe.sh --run
scripts/audio-probe.sh --receiver simulator --run
scripts/audio-probe.sh --receiver rtlsdr --frequency 100000000 --run

# Native hardware checks
iio_info -S usb
rtl_test -t
```

Do not leave `rtl_test` running while probing or using the app. Avoid two Pluto sessions with the same URI. For the separate [zero-I/Q burst](hardware-setup.md#transmitter) or [OTA tone](hardware-setup.md#ota-validation), verify the physical setup and follow the linked commands. Both activate the TX chain.

## Working Conventions for the Next Agent

- Coordinate shared changes across modules. App UI in `ChromaSDRApp`; DSP in Core; device lifecycle in Hardware; scanning/persistence/playback in Features.
- Every suite exposes `public func <name>Tests() -> [TestCase]` and is registered in `Sources/ChromaSDRTests/Main.swift`.
- Use the custom test executable. Use `package` access for internals needed by the release suite.
- Preserve session isolation, one audio source, duplicate-device rejection, shared `BookmarkStore`, and session/revision/capture-token guards.
- Update docs when behavior changes; do not leave “planned” labels on shipped features or vice versa.

## Maintaining This Handoff

Update this file in the same commit as any change that affects capabilities, verification, risks, safety boundaries, module layout, or the next-work queue. Keep it current-state oriented; put detailed measurements in `validation.md`, rationale in ADRs/design notes, and only the actionable summary here. At session end, verify the Baseline, Current State, Verification Evidence, Known Risks, and Next Work Queue against `git log` and the tests.
