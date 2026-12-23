# Validation Log

The [feature coverage report](feature-coverage.md) lists the software checks. For the latest 325 MHz measurements, see [keyed clock and fixed reference](325mhz.md). Each entry below describes the build and hardware used at the time. Short revision IDs identify development builds that may predate the public repository. Paths under `dist/validation/` refer to local run outputs. The [testing guide](testing.md) explains how to generate fresh logs.

## Live memory with seven packs

On December 24, 2026 the signed release app received FM at 100 MHz from a local RTL-SDR. All seven feature packs were loaded. One pane showed a 2.048 MS/s span, a waterfall and a 2,048-bin Hann FFT with eight-frame averaging. Audio was off. Each measurement window contains 30 samples taken about two seconds apart, using macOS `footprint` and `ps`.

| Time since launch | Physical footprint, median (range) | Readings below 100 MB | Median RSS |
| --- | ---: | ---: | ---: |
| 13–72 s | 114 MB (94–120 MB) | 4/30 | 182.9 MiB |
| 151–210 s | 94 MB (94–94 MB) | 30/30 | 153.3 MiB |

The spectrum and floor updated before and after each window. Reception continued between windows. The reported peak was 138 MB. The local test suite ran in another process during the first window. Early in the run, `vmmap` showed a 16 MB empty malloc region still resident. It later disappeared. A separate experiment asking the allocator to release unused pages after the waterfall filled still measured a 109 MB first-minute median. The app keeps all 512 full-precision rows.

An earlier session ended with a USB read timeout (-7). The standalone probe reproduced the timeout. A volatile USB reset of the affected tuner restored reception. The repeat probe delivered 25,460,736 samples without indexed gaps. In two later checks, returning to RTL reception after a completed [keyed text frame](325mhz.md) and after a missed transmit deadline each produced fresh samples with zero indexed gaps. The cause of the earlier timeout remains unknown.

## Sampling clock trials

On December 24, 2026, the [legacy OFDM decoder](ofdm-channelization-design.md#sampling-clock-and-carrier-tracking) decoded 24 of 24 synthetic 939-byte frames. The trials combined 6, 12, 24 and 54 Mb/s, sampling clock offsets of 0 and ±60 ppm, and either 0 or +3 kHz added after the long training field. Each signal included 17.5 kHz of carrier offset and deterministic noise. The largest sampling clock error was under 0.75 ppm.

Three paired release runs used dense synthetic frames at 20 MS/s. Median standalone decoder throughput rose from 6.98 to 29.92 MS/s at 6 Mb/s and from 1.12 to 5.98 MS/s at 54 Mb/s. At the higher bit rate the decoder still processed fewer samples per second than arrived. These measurements cover the decoder in isolation. A separate 75-iteration pilot interpolation benchmark with 8,192 bins and 1,024 pilots fell from 83.73 to 2.62 ms with the same checksum.

## RTL Oscillator pack and generic radio checks

On December 21 the signed app loaded all seven packs. Settings showed **RTL Oscillator** enabled with its own removal control. An independently signed copy with only that bundle omitted reported the missing pack and loaded all six others. The two shortcuts disappeared. The copy received the local RTL-SDR at 100 MHz, 2.048 MS/s, audio off. Switching to Transmitter offered just the available Pluto and showed TX off. The host executable contained none of the oscillator plan, coordinator or fundamental decoder symbols.

In the full app, **Receiver → Fundamental Text…** started the RTL-SDR at 325.315 MHz and 2.048 MS/s. It searched for a reference and stopped. This checked receiver setup and release. The live decode test used a different receiver as the RTL-SDR was sending. Synthetic I/Q at 225,001 and 2,048,000 S/s decoded a 915 MHz frame with −3 ppm relative error. Simulated SoapySDR streams exercised CF32, CS8 and CS16 with different full-scale values. Physical integer-format radios remain unverified.

The transmitter menu offered the serial-numbered RTL Oscillator and Pluto. **Preview** showed the predicted PLL and fourth harmonic values without transmitting. The default 325 MHz three-position send completed. A continuous carrier was interrupted with **Stop** during startup. The driver acknowledged standby and close. Those acknowledgements describe the driver, with no independent power measurement.

For direct text the signed app used the 915 MHz preset at 32 baud. The independent receiver ran on a Pluto at 915.315 MHz and 2,097,152 S/s. A single 58-symbol frame delivered **LO**. With the listener still running, a timed burst of 3,625 ms sent 116 symbols and delivered two more **LO** messages. All three passed CRC-16. The last send reported standby and close, and returning to Receiver restored 100 MHz. This short trial covers the transmitter integration. The longer [rate comparison](#fundamental-text-on-other-carriers) describes the dependence on symbol rate, clocks and placement.

`swift build` and `CHROMASDR_TOOL_FIXTURE="$PWD/dist/PeakMeter.bundle" swift run ChromaSDRTests` passed all 1,096 debug cases before the final cross-window reservation changes. After those changes 32 focused debug executions passed, including offscreen Send and Stop, script preflight and cancellation, generic input clocks, pack isolation and device selection. The visible app also expanded and collapsed Preview.

`scripts/build-app.sh` and `codesign --verify --deep --strict dist/ChromaSDR.app` passed. With the saved recording fixtures and both hardware libraries configured, `scripts/test-matrix.sh --bin-dir .build/release --hardware 60 --logs "$out/matrix"` passed 1,149 distinct Swift cases and all auxiliary checks. WFM ran simultaneously for 60.006 seconds with the RTL at 107.5 MHz and the Pluto at 2.4 GHz. Both reported zero indexed gaps and zero queue drops and stopped cleanly. Logs are in `dist/validation/rtlpack-47cc8ee/` on the test Mac.

The seven-pack release ran one RTL receiver at 100 MHz, 2.048 MS/s with a 2,048-bin Hann FFT, waterfall visible and audio off. All packs were enabled, with no tool windows open. Starting about 19 seconds after launch, 30 `footprint -p` and `ps` samples two seconds apart measured **92 MB median physical footprint**. 28 of 30 were under 100 MB. The process peak was 140 MB. Median RSS was 181.45 MiB and median CPU was 32.3% of one core. See `seven-pack-memory.csv` in the same log directory. This measures ordinary reception. Resource use during concurrent tools or multiple receivers can be higher.

## Continuous text at 325 MHz

### In-band tracking and packed text

On December 21 a local R820T/2 keyed the 32 PLL positions around 325.000 MHz. A separate Pluto stayed in the fundamental band throughout. The streaming receiver used its own samples, in-band reference, preset center, symbol duration and relative clock setting. It had no fourth-harmonic samples, sent text, length, start time, tuner status or keying clock. The radio reported 2,097,151 S/s. The test harness started reception 2.347 seconds before opening the tuner. Each multi-message row used one uninterrupted tuner run with different frames concatenated without pauses. Decoding ran concurrently and continued for 1.625 seconds after sending.

**Development results** distinguish the decoder running at the time of transmission from later replay through the revised receiver. Replay reads only the saved 65,536 S/s complex baseband. Each run starts with an empty detector. These captures informed the pilot window, path limits and reacquisition logic.

| Seconds per symbol | RX MHz / dB | Sent in order | Live CRC passes | Replay CRC passes |
| ---: | --- | --- | --- | --- |
| 1 | 325.315 / 68 | RX | — | — |
| 0.75 | 325.100 / 73 | UP | — | — |
| 1.125 | 325.100 / 73 | HI, RF, Z9 | HI | HI, RF, Z9 |
| 1.25 | 325.100 / 73 | OPEN, RADIO, FRAME123 | — | OPEN, RADIO |
| 1.125 | 325.315 / 73 | WAVE, 37, LINK9 | WAVE | WAVE, 37 |

WAVE carried 32 text bits in 74 symbols over 83.25 seconds (0.384 bit/s). A separate experimental 1 s attempt stopped on an I²C fraction-write error. The driver entered direct sampling standby. The production path keeps full retunes at these rates.

**Fresh trials** used the longer tracker, bounded list decoder and automatic packed text recognition at 325.315 MHz and 73 dB. The displayed rate counts the original UTF-8 bits divided by frame airtime. Timing excludes setup, shutdown and gaps between separate sends.

| Seconds per symbol | Sent in order | Live CRC passes | Elapsed symbol time |
| ---: | --- | --- | ---: |
| 1.25 | HELLO WORLD!, GOOD COPY, TEST | TEST | 337.5 s |
| 1.5 | READY, NATIVE RADIO, GO | READY, NATIVE RADIO, GO | 357 s |

The 1.25-second recording contained 340.31 seconds of samples versus roughly 342 seconds expected with setup and shutdown. The best alignment of the known sequence moved earlier by about 1.9 seconds inside GOOD COPY while a build was running. The adapter reported zero indexed gaps. These observations cannot locate the loss. TEST reacquired independently. It took 66 symbols, 82.5 seconds, or 0.388 text bit/s.

At 1.5 seconds per symbol the receiver emitted READY, NATIVE RADIO and GO once each, at 114.49, 273.37 and 360.37 seconds of input. The first two used packing and GO used ordinary UTF-8. NATIVE RADIO used 106 symbols in 159 seconds for 96 original text bits (0.604 bit/s). All three frames together carried 152 original bits in 357 seconds (0.426 bit/s). The radio stream reported zero indexed gaps. Logging every ten seconds showed less than 1 ms change in elapsed time minus sample time over 360 seconds. The driver acknowledged standby and close. The in-band reference fell below threshold after shutdown. This does not measure absolute radiated power.

**Signed app.** In Transmitter → RTL Oscillator → Fundamental text, the 325 MHz preset with **Pack A–Z** enabled produced a 90-symbol sequence for AIR TEST. The receiver used 325.315 MHz, 2.097152 MS/s, 73 dB and the default +2 ppm. With **Once → Send Text**, 1 s and 1.5 s both acquired sync and left the transcript empty. At 2 s the app displayed AIR TEST once under **Received · CRC verified** after 180 seconds (0.356 text bit/s). All three sends reported 90 symbols, standby accepted and device closed. **Stop Listening** preserved the verified message and returning to Receiver restored the stopped 100 MHz pane. Across the fresh harness and app trials, 1.5 s yielded three CRC passes in four attempts. Try 2 s when a frame fails to arrive.

An offline negative control fed 250,000 independent 32-tone noise rows with exponentially distributed energies into one timing phase and marked the reference present throughout. The receiver flagged 3,131 possible preambles and accepted no messages. This checks one synthetic noise model. The live sample size and single radio pair limit conclusions about reliability and false accept rates.

`swift build` and `CHROMASDR_TOOL_FIXTURE="$PWD/dist/PeakMeter.bundle" swift run ChromaSDRTests` passed all 1,099 debug tests. `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='RTL oscillator UI' .build/debug/ChromaSDRTests` passed 1/1. `scripts/build-app.sh` loaded all seven packs and `codesign --verify --deep --strict dist/ChromaSDR.app` passed.

### Earlier receiver baseline

On December 21 the [native text receiver](hardware-setup.md#test-the-325-mhz-fundamental) used an R820T/2 with extended librtlsdr 0.9 and a native Pluto. The Pluto stayed at 325.315 MHz with 68 dB gain and a reported 2,097,151 S/s. Only I/Q and the configured symbol duration enter the decoder. There was no fourth-harmonic observation, tuner status input, shared slot boundary, message length hint or message-dependent mask.

The test harness started a continuous Swift listener before opening the tuner, sent finite frames through the app's oscillator driver and kept listening through the quiet interval. The tuner reported standby and close after every attempt. The seven native harness listening sessions reported zero indexed discontinuities. The 2.5 s check used a separate continuous 334 s capture with the same tone sequence. Offline replay through the Swift tone bank and decoder found TEST at 186.12 s and OK at 331.25 s.

| Symbol duration | Live trials including app | CRC-verified text | Missed |
| --- | ---: | --- | --- |
| 1 s | 0/2 | — | GO, UP |
| 1.25 s | 1/2 | TS | FM |
| 1.5 s | 5/6 | RF, HI, MAC, RADIO, SDR | CHROMASDR325 |
| 2 s | 1/2 | FAST | RX |

RF and HI arrived in the same receive stream. The fastest recovered symbol duration was 1.25 s. TS took 72.5 s for 16 payload bits. MAC took 99 s for 24 payload bits. The 12-byte trial acquired sync but yielded no valid frame after 207 s. The rate shown in the panel excludes tuner setup, shutdown and inter-frame pauses. These small samples characterize one radio pair and coupling path. Reference strength varied during some frames. Driver acknowledgement only confirms the requested cleanup operations.

With the signed app, **Start Listening** followed by **Send Text** at 1.5 s recovered RADIO once after 82 symbols, or 40 payload bits in 123 s (0.325 bit/s). With the same listener still running, a second **Send Text** reacquired after a quiet interval and decoded SDR in 99 s. The transcript showed both messages once. The panel showed sync, then standby and close for each send. **Stop Listening** stopped reception and preserved the transcript. Neither send reported a stream gap. Two physical footprint samples during the simultaneous tuner and Pluto run measured 124 MB each. This session had previously run the RTL receiver, opened Settings, installed and exercised Peak Meter, then removed it. The earlier 96 MB median applies to the [single-receiver workload](#feature-packs-and-live-memory).

Synthetic tests inject drifting phase at the projection stage, cross arbitrary frame boundaries, erase two data symbols and check consecutive UTF-8 messages. A spliced frame with a valid convolutional path and the wrong CRC, a missing reference and a stream gap all yielded empty transcripts. The receiver suppresses duplicate decodes from overlapping timing windows.

## Fundamental text on other carriers

[Fundamental text](hardware-setup.md#send-and-receive-fundamental-text) accepts an oscillator center in MHz. The same R820T/2 and Pluto were tested with 32 distinct PLL positions and an independent streaming receiver. The receiver stayed 315 kHz above each selected center. The 325 MHz reference stayed near 324.993 MHz when the center moved. The other frequencies use direct tone measurements with a +2 ppm relative clock estimate. No fourth-harmonic observation was used.

Each cell counts exact CRC-verified messages over attempted sends, including USB deadline failures. Only attempts with a recorded send start enter the denominator. The final results include both the Swift hardware harness and the signed app. Earlier columns describe development trials before limiting interference from a single tone.

| Center | Baud | Earlier | Final | Observations on the final detector |
| --- | ---: | ---: | ---: | --- |
| 915 MHz | 16 | 0/1 | — | No repeat at this rate |
| 915 MHz | 32 | 9/10 | 11/11 | Ten harness frames and one app frame |
| 915 MHz | 64 | 6/7 | 0/1 | Deadline missed at symbol 95 |
| 915 MHz | 128 | 3/4 | 2/3 | TEST and MAC passed. A 12-byte send stopped at symbol 80 |
| 920 MHz | 32 | 0/5 | 4/5 | Three harness frames passed. LIVE920 passed on the second app send |
| 920 MHz | 64 | — | 2/2 | CHROMASDR915 and TEST passed |
| 920 MHz | 128 | — | 0/2 | Both sends completed |
| 433.92 MHz | 32 | 0/3 | 0/3 | All three sends completed |
| 433.92 MHz | 64 | — | 0/2 | Both sends completed |
| 433.92 MHz | 128 | — | 0/1 | USB timing failure |

An earlier 925 MHz trial lost PLL lock and ended. In a 920 MHz capture, the mean power in one detector bin before keying was about 165 times the median bin power. The revised detector limits the influence of the two strongest bins on its normalization and caps the score contributed by each tone. Replaying the same I/Q recovered SYNC and HI. All six recorded 915 MHz frames still decoded. Replays are excluded from live counts.

At 915 MHz, one uninterrupted listener recovered A, CHROMASDR915, AA, 101010, RADIO, 信号 and 123456789012 at 32 baud. The signed app showed ChromaSDR915 once in the transcript. A 12-byte frame takes 138 symbols or 4.3125 s at 32 baud, for 22.26 payload bit/s. The fastest successful development trial at 915 MHz carried CHROMASDR915 in 1.078125 s at 128 baud, or 89.04 payload bit/s. A repeat missed its deadline. Rates exclude tuner startup, standby and inter-frame pauses.

The app retuned its listener from 915.315 MHz to 920.315 MHz with the preset change. Entering 145.500 MHz manually showed a valid send preview and disabled reception outside this Pluto’s range. Entering 885 MHz blocked both actions because the tones crossed a divider boundary. These last two were preview checks. The usable frequency range and receive performance depend on the devices, signal path and oscillator errors.

The debug run with the Peak Meter fixture passed 1,091/1,091 before the final interference adjustment. The final build passed all 24 focused debug cases for fundamental text, 325 MHz text, RTL oscillator and feature packs. The release matrix with the same fixture passed 1,118/1,118 default and UI cases, 1,144 distinct Swift cases overall and all auxiliary checks. The hardware soak measured 60.004 s of simultaneous reception with zero indexed gaps or dropped samples. Both devices stopped, four recordings verified and the signed app passed the six-pack load check.

## Settings and installed tools

In the signed app, ⌘, opened General. The waterfall preference changed and restored, and the default volume showed 70%. The Plugins tab removed and reinstalled Channels. The native chooser accepted a locally built [Peak Meter](../Examples/PeakMeter) and prompted with its identity and path. The Plugins menu opened the idle display, then showed live RTL readings of −53.8 dBFS at 100.799 MHz and −56.0 dBFS at 100.791 MHz. Removing the tool deleted the managed copy, retained the signed source and left all six included packs enabled.

With `CHROMASDR_TOOL_FIXTURE="$PWD/dist/PeakMeter.bundle"`, the debug runner passed 1,089/1,089 tests. The release matrix passed 1,116/1,116 default and UI cases and 1,142 distinct Swift cases overall, plus all auxiliary checks. Concurrent RTL and Pluto WFM ran for 60.002 s. The stress check verified four recordings. The release package passed deep strict signature verification and all six pack registrations.

## Narrowband FM CPU checks

The release profile identified two costs in `NFMDetector`. The digital squelch detector compared each window against 4,784 code, rotation and polarity entries. It now corrects up to three bit errors using the Golay syndrome and looks up the first matching alias. The tone squelch detector runs independent Goertzel recurrences in groups of eight with the same double precision, sample order and thresholds.

A comparison harness enumerated zero through three bit errors around all original DCS entries, preserving first-match priority. The updated decoder matched the code, inversion and error count or rejection for all 8,388,608 possible 23-bit windows. Of these, 4,898,816 had a supported match. All 450 comparisons of tone state, confidence and gate across the 50 standard CTCSS tones and nine uneven blocks agreed exactly. The regression suite includes all 2,048 correctable patterns around D023 and the last tone at 254.1 Hz.

In an isolated optimized build, a 60-second synthetic two-tone input cost 10.59 ms of process CPU per second before and 2.76 ms after. The [app comparison](#feature-packs-and-live-memory) then ran again against `d0dc68f` in the order old, new, new, old, old, new. Each run used the same fixture receiver, a 1,280 × 820 point workspace and 2,048 bins. The current build enabled all six pack factories. CPU time came from `CLOCK_PROCESS_CPUTIME_ID`, measured for ten seconds after two seconds of reception. Footprint was sampled eight seconds after launch.

| Metric | Previous app | With packs and optimized detector |
| --- | ---: | ---: |
| Median process CPU, one core | 27.0% | 26.8% |
| CPU range | 27.0–28.1% | 26.7–28.2% |
| Physical footprint | 150–153 MB | 83–86 MB |
| Spectrum model change notifications per run | 392 | 392 |

The whole-app CPU ranges overlap. This comparison shows a repeatable memory improvement with similar CPU usage. The change count includes diagnostics and spectrum publication. It does not count rendered frames.

The focused release checks passed 18 NFM cases. With all packs disabled by launch arguments, the offscreen recording UI passed 3/3 cases including I/Q and WAV capture and replay. The spectrum and I/Q playback filters passed 45/45 and 10/10 cases respectively.

## Feature packs and live memory

On December 21 the ad hoc signed release opened all six packs through native controls. Analysis showed live signal statistics, Channels showed schedules, Satellite showed its TLE editor, and Traffic exposed ADS-B settings. The Python console opened and Control showed the inactive local server. The **Plugin Manager** opened with Command-comma. **Core Only** persisted across a restart. A separately signed copy with the entire PlugIns directory removed started live RTL-SDR reception, tuned from 100 to 100.0125 MHz and stopped. **Enable All** restored all six selections.

The live tests used a single 1,280 × 820 point window on the same Retina Mac with accessibility inspection enabled, FM at 100 MHz, RTL-SDR at 2.048 MS/s, a 2,048-bin Hann FFT, averaging 8, waterfall visible and audio off. All six packs were enabled during the revised run. No tool sheet was open. The previous release at `d0dc68f` measured 168 MB with macOS `footprint`, including 42 MB attributed to unmapped graphics allocations and 12 MB to IOAccelerator. The revised live plot uses the native backing store at this FFT size. It retains 512 rows of full-precision bins, the same display cadence and all receiver tools.

Before the NFM optimization the revised app measured **92 MB median** over 30 samples taken about two seconds apart from 18 to 77 seconds after launch. Twenty-nine samples measured 88–94 MB and one measured 105 MB. `vmmap` reported 91.7 MB at 70 seconds and a 139 MB process peak. Median resident size from `ps` was 149,696 KiB (146 MiB). Physical footprint and RSS have different accounting. The sub-100 MB result applies to typical physical footprint in this configuration. Larger windows, FFTs above 4,096 bins, multiple panes, other views and temporary allocations can increase it.

A separate release fixture comparison used the same window size, a simulated receiver and the same 2,048-bin display. With all factories registered, three runs measured 83 MB each at eight seconds, down from 150–153 MB. Median process CPU over ten seconds after two seconds of reception rose from 31.1% to 32.5% of one core. This prompted a separate narrowband FM detector optimization.

`swift build`, `swift run ChromaSDRTests` (1,080/1,080), `scripts/build-app.sh`, the six-module loader check and deep signature verification passed. The release matrix with `--hardware 60` passed 1,133 distinct Swift cases and the auxiliary checks. RTL-SDR and Pluto ran WFM together for 60.005 seconds with zero indexed gaps and zero queue drops. Both stopped and all four restart recordings verified.

### Final release check

After the NFM optimization the signed app ran the same live test. Over 30 samples taken at two-second intervals from 15 to 75 seconds after launch, the median physical footprint was **96 MB**. Twenty-eight measured 86–99 MB. The other two measured 104 and 149 MB. `vmmap` reported 95.6 MB with a peak of 153.1 MB. Median resident size was 193,120 KiB (188.6 MiB). Switching the live FFT to 8,192 bins, zooming to 2× and returning to 2,048 bins preserved the zoom. Reset restored the original span, spectrum and scrolling waterfall. Physical footprint settled at 97 MB after a peak of 173.1 MB. Stop and Quit released the receiver.

`swift build`, `swift run ChromaSDRTests` (1,082/1,082), `scripts/build-app.sh`, `dist/ChromaSDR.app/Contents/MacOS/ChromaSDR --check-packs` and `codesign --verify --deep --strict dist/ChromaSDR.app` passed. The [hardware matrix](testing.md#full-test-matrix) ran with the local recordings and Hamlib fixtures.

```sh
scripts/test-matrix.sh --bin-dir .build/release --hardware 60 --logs dist/validation/packs-d0dc68f/matrix
```

All 1,135 distinct Swift cases and auxiliary checks passed. RTL-SDR at 107.5 MHz and Pluto at 2,400 MHz ran WFM concurrently for 60.002 seconds with zero indexed gaps or queue drops. Both stopped. The recording stage verified all four recordings with no discontinuities or dropped samples.

## In-band clock tracking at 325 MHz

On December 21 the [direct diagnostic](hardware-setup.md#test-the-325-mhz-fundamental) used an R820T/2 with the extended librtlsdr 0.9 driver and a Pluto fixed at 325.315 MHz, 2,097,151 S/s and 68 dB gain. The tuner used the manual LNA profile and disabled PLL dithering. Each full retune checked the tuner lock, divider and cached frequency. The receiver used a 16,384 Hz window around 325 MHz. This entire experiment used the fundamental band. The earlier [reference-assisted byte](#blinded-325-mhz-byte) took about 165 seconds.

Four development recordings showed a common drift of roughly 20 Hz during warm-up. A persistent line near 324.9926 MHz followed the keyed positions and disappeared when the tuner closed. Its origin is unknown. The decoder searches for that line 7,380–7,440 Hz below 325 MHz and tracks residual phase with a Gaussian filter of width 1.2 Hz. It measures the 16 direct tones relative to the line, using the empirical 8,055 Hz spacing to the nominal center. This calibration is specific to the tested setup.

A degree-one polynomial over GF(16) maps one byte to a sequence of tones. Each slot uses a fresh random mask nibble. The decoder knows the slot boundaries and mask. It receives no byte, sender readbacks or tuning timestamps. It scores all 256 candidates by bounded, quantized matched-filter amplitudes. Under the noise-only hypothesis the independent mask makes each slot uniform over 16 choices. Convolving their score histograms gives a tail probability, multiplied by 256 for selection. A supported candidate requires a consistent reference, a unique winner, positive excess over closed samples and a corrected per-frame bound at most 0.01. This bound measures evidence for keying. It does not estimate the probability of a correct byte.

The following 26 new frames used the fixed calibration. Timing includes retunes, ring discard and capture. It excludes the five-second warm-up and closed controls. A match counts the top prediction. Acceptance also requires the confidence checks.

| Slots × seconds | Frame time | Payload bit/s | Matches | Accepted |
| --- | ---: | ---: | ---: | ---: |
| 8 × 0.75 | 8.62 s | 0.928 | 0/1 | 0/1 |
| 12 × 1 | 16.12 s | 0.496 | 1/1 | 0/1 |
| 16 × 1 | 21.45–21.96 s | 0.364–0.373 | 5/5 | 2/5 |
| 12 × 1.5 | 22.34–22.63 s | 0.353–0.358 | 5/5 | 4/5 |
| **14 × 1.5** | **26.00–26.58 s** | **0.301–0.308** | **5/5** | **5/5** |
| **16 × 1.5** | **29.74–30.14 s** | **0.265–0.269** | **5/5** | **5/5** |
| 24 × 1 | 32.45 s | 0.247 | 1/1 | 1/1 |
| 32 × 0.75 | 35.08 s | 0.228 | 1/1 | 1/1 |
| 24 × 1.5 | 45.07–45.21 s | 0.177–0.178 | 2/2 | 2/2 |

Across all 26 trials, 25 top predictions matched and all 20 accepted predictions were correct. The fastest setting to pass five out of five trials used 14 slots. It recovered `23 18 CD A8 8C` in hexadecimal. The 16-slot default recovered `21 E5 95 AF 7A`. The fastest individual accepted byte took 21.77 seconds (0.367 payload bit/s). The closed-control run failed reference acquisition as expected. One shorter frame picked an incorrect byte and failed the confidence check. The test establishes repeatability on this pair over short runs. A continuous receiver still needs independent frame timing, integrity checks and validation across radio pairs and coupling conditions.

## RTL oscillator rate and frequency checks

### What the driver changes

The [R820T2 register description, page 9](https://www.rtl-sdr.com/wp-content/uploads/2016/12/R820T2_Register_Description.pdf#page=9) and [librtlsdr at cd36c28](https://github.com/librtlsdr/librtlsdr/blob/cd36c28815592af4080d71181964909125a74f44/src/tuner_r82xx.c#L913-L1146) describe the mixer divider and 16-bit fractional PLL setting. For this tuner at 325 MHz, the VCO runs near 2,600 MHz and the mixer divider is eight. A strong line at 1,300 MHz is consistent with half the VCO frequency. The measurements cannot locate its physical coupling path. The [rtl-trx beacon](https://github.com/tejeez/rtl-trx/blob/master/beacon.c#L74-L90) also uses a 4× component and skips redundant retunes. The [modified-board experiment](https://www.rtl-sdr.com/using-the-rtl-sdr-as-a-transmitter/) involved a physical connection to the chip. These tests used the existing USB dongle and antennas.

The two binary tones and center use fractional words `0x2374`, `0x238e` and `0x23b0` in ascending order. Only the low byte, register `0x15`, changes. The [driver’s public register calls](https://github.com/librtlsdr/librtlsdr/blob/cd36c28815592af4080d71181964909125a74f44/src/librtlsdr.c#L2018-L2063) open and close the I²C repeater for each operation. The [tuner functions](https://github.com/librtlsdr/librtlsdr/blob/cd36c28815592af4080d71181964909125a74f44/src/librtlsdr.c#L546-L559) can perform the same write and status check with the repeater held by one worker. Registers 0–4 are live. The divider bytes come from [cached writes](https://github.com/librtlsdr/librtlsdr/blob/cd36c28815592af4080d71181964909125a74f44/src/tuner_r82xx.c#L1575-L1600).

At 325 MHz, a full retune and checks took a median 69.08 ms over 20 transitions. The public low-byte write and status check reduced this to roughly 28 ms. Holding the repeater reduced it to about 7 ms. These measurements include host scheduling and readback. A second radio is necessary to measure when the tone actually changes.

### Direct reception at 325 MHz

Reanalysis of the previous mixer-gain recording suggested a weak line about 649 Hz above the calculated PLL frequency. The narrowest search was chosen after examining the data. A fresh run used a fixed +649 ±2 Hz window, 32 randomized pairs (seed 761208), one second per tone, manual mixer gain, dither disabled, 68 dB Pluto gain and 325.315 MHz Pluto center. It recovered 21/32 pairs (paired randomization p = 0.0613). The high tone was 1.37 dB below its closed control. A separate search from +550 to +750 Hz corrected for all 201 trials also failed (p = 0.339). This trial did not confirm the original observation.

The next two tests interleaved 325 MHz observations and short 1,300 MHz references. Each group of eight randomized pairs had RTL-closed controls before and after. Pluto recorded 1.5 s per position at 325 MHz, alternating between 325.210 and 325.315 MHz receiver centers by group. Before and after each two pairs, a 375 ms capture on a fixed reference schedule at 1,300.250 MHz measured the clock offset. Dividing the observed frequency by four and subtracting the configured PLL value gave a prediction at 325 MHz. The estimator interpolated the predicted error between references, then integrated ±2 Hz around each of the two predicted lines in the direct recordings.

The decision required a one-sided paired randomization p ≤ 0.001, at least 24/32 correct, positive contrast for each tone against both the alternate tone and the closed controls, positive mean contrast at both receiver settings and zero clipping.

| Seed | Correct at +210 / +315 kHz | Paired p | Low / high vs alternate | Low / high vs closed | Result |
| --- | --- | --- | --- | --- | --- |
| 761209 | 15/16 and 10/16 | 0.0000182 | +1.82 / +1.47 dB | +1.43 / −0.36 dB | High tone failed the closed control |
| 761210 | 13/16 and 13/16 | 0.0000477 | +1.01 / +2.79 dB | +3.45 / +1.69 dB | Passed |

Both recordings had zero clipped components. The second trial passed with no frequency correction fitted to the direct data. A separate exploratory frequency scan peaked at the predicted offset in both runs. This supports a weak keyed component at 325 MHz in this setup. The fast text frames below used the much stronger 4× component.

### Blinded 325 MHz byte

The [standalone diagnostic](hardware-setup.md#test-the-325-mhz-fundamental) encodes one withheld byte with a binary [32,8,12] error-correcting code. A fresh four-byte random mask swaps the order in each low/high pair. The 20 reference recordings follow a fixed alternating sequence independent of the 32 coded bits. The decoder receives the mask, receiver settings and I/Q recordings. It estimates clock error from the reference recordings at fixed intervals with no sender timestamps or key labels. All message evidence comes from the direct 325 MHz recordings.

The decoder ranks all 256 byte values by signed mean pair contrast. It requires at least 24 matching pairs, positive margins at both frequencies and receiver offsets, positive contrast against the RTL-closed samples and a one-sided randomization probability at most 0.01 after multiplying by 256. This is a detector with a statistical check. Each blind trial needs a separate comparison to the withheld byte.

Both predictions matched the withheld bytes. The first recording used the prototype capture schedule. The second used the packaged diagnostic. Replaying each archive with `rtl_lo_fundamental.py --analyze` reproduced the prediction.

| Byte sent and recovered | Correct pairs | Best / next score | Low / high vs closed | Corrected p bound |
| --- | --- | --- | --- | --- |
| `0x69` | 28/32 | +2.029 / +1.471 dB | +0.411 / +3.082 dB | 0.00710 |
| `0xFA` | 24/32 | +1.772 / +1.236 dB | +1.253 / +2.065 dB | 0.00661 |

Each byte took about 165 seconds and 924 MiB of I/Q. This is evidence for slow coded reception in this setup. The tests used a separate reference at four times the oscillator frequency. They do not establish unassisted reception, a reliable byte error rate or the range of the signal.

### Faster frames near 1,300 MHz

All measurements used a 325 MHz RTL oscillator. The [Pluto monitor](hardware-setup.md#receive-an-app-message-with-pluto) received continuous spectra and used the selected rate, number of tones and nominal oscillator frequency. It fitted start and clock error from the alternating preamble, then checked the payload length, padding, UTF-8, CRC, quiet controls, clipping and the weakest symbol. Acceptance required 10 dB above baseline and 6 dB above the next tone. A binary USB tuning benchmark stopped at 256 baud when the second symbol missed its deadline. It requested standby and closed normally.

The 8-FSK timing trials used three different 12-byte messages per rate. They used the Swift hardware code and a separate continuous Pluto monitor. Count a frame as received only when it meets every criterion.

| Baud | Raw bit/s | Verified frames | Nominal frame time |
| --- | --- | --- | --- |
| 128 | 384 | 3/3 | 359.4 ms |
| 160 | 480 | 3/3 | 287.5 ms |
| 192 | 576 | 2/3 | 239.6 ms |

One 192-baud frame carried `Chroma-192-A`. Its 38 measured tone changes gave 192.13 baud, with an 11.1 dB minimum margin. The 96 payload bits took 46 symbols including synchronization, length, checksum and padding. Pluto saw 307.6 ms of activity including the initial lock and final hold. The sender took 831 ms to open the device, run and release it. These are short trials. The rate menu labels 160 and 192 baud experimental.

Four equally spaced tones placed one signal near a persistent line at 1,300 MHz. Moving the inner tones to the quarter points preserved the span. Four-tone frames then passed at 32, 64 and 128 baud. The 192-baud trial fell below the 10 dB minimum. The receiver also supports recordings with overlapping FFT windows to resolve short symbols.

### Fast messages from the signed app

The first three 8-FSK checks used **Receiver → RTL Oscillator…** and a Pluto at 1,300.250 MHz, 56 dB gain and 2,097,151 samples/s. At 128 baud the monitor decoded `Pluto RX 128` with a 6.81 dB minimum margin. At 160 and 192 baud the CRC matched but the weakest symbols measured 8.8 and 8.6 dB above baseline, with margins of 5.2 and 5.6 dB. Both failed.

The monitor now uses longer Hann windows when the tones are close together. For these frames the FFT grew from 2,048 to 4,096 samples, reducing bin spacing from 1,024 to 512 Hz. Overlap keeps at least eight time steps per symbol. A fixed line near the third tone is easier to distinguish at the finer spacing.

Five new transmissions compared the two FFT lengths on identical Pluto I/Q blocks for each row. The monitor received no expected text, start time or symbol decisions. The same strength and margin limits applied throughout.

| Text entered in the app | Measured baud | Minimum margin at 2,048 samples | Minimum margin at 4,096 samples | Minimum strength at 4,096 samples |
| --- | ---: | ---: | ---: | ---: |
| `Pluto RX 128` | 127.98 | 11.59 dB | 15.13 dB | 19.16 dB |
| `Pluto RX 160` | 159.99 | 10.56 dB | 14.42 dB | 18.39 dB |
| `Pluto RX 192` | 191.88 | 10.72 dB | 15.91 dB | 20.98 dB |
| `Signal-192-B` | 192.08 | 6.4 dB | 8.70 dB | 13.27 dB |
| `RF check π!` | 192.02 | 9.78 dB | 14.25 dB | 19.70 dB |

The 4,096-sample monitor recovered all five messages with valid checksums, quiet controls and zero clipping. The shorter window failed the strength test for `Signal-192-B` at 9.9 dB. The higher margins describe receiver processing on the same recordings. The 192-baud frames carried 576 raw bit/s and 96 payload bits in 239.6 ms, about 401 payload bit/s during the frame. Measured activity lasted 297–309 ms. Opening and releasing the tuner takes additional time. A separate 4-FSK send of `RF check π!` at 128 baud also passed, with an 11.88 dB minimum margin.

### Stopping a fast tuner update

Two 120-symbol binary messages at 8 baud exercised the same single-byte update path while leaving time to operate the controls. Each would have lasted 15 s. **Stop** reported 28 completed symbols, standby accepted and device closed. **⌘Q** during symbol 34 of the second run exited the app. The monitor rejected both incomplete frames.

Pluto measured the stronger of the two expected lines within +2.5 ±0.4 kHz of their predicted fourth harmonics. In 15.625 ms windows the signal exceeded baseline by at least 15 dB for 3.66 s with Stop and 4.38 s with Quit. The respective median levels during activity were +31.9 and +31.7 dB. No further window met that threshold in either recording, with over 12 s and 9 s of observation remaining. This checks the two measured bands only.

### Multitone release checks

The debug suite passed 1,076/1,076. The focused release suite passed 14/14 including the native panel. The [release matrix](testing.md#full-test-matrix) passed 1,124 distinct Swift cases and all auxiliary checks. Five additional [recorded and remodulated cases](testing.md) passed separately, bringing the release total to 1,129 distinct cases. The focused suite overlaps the matrix.

Both radios reopened after Quit. Each delivered ten probe frames. Three hardware control cases passed. WFM ran simultaneously for 60.002 s on the RTL-SDR at 107.5 MHz and Pluto at 2,400 MHz with zero indexed gaps or queue drops. Both stopped. Two recording cycles verified all four files and 16,580,608 samples. Independent libiio readback showed −89.75 dB Pluto TX gain and zero scale on all four DDS channels.

Offline replay reproduced the classifications of 46 previous monitor recordings, including 24 accepted and 22 rejected. The new synthetic 8-FSK test adds a steady line 1.1 kHz from the third tone, 10 dB above the keyed signal. At 160 baud the 2,048-sample monitor rejected the fixture with a 3.3 dB minimum margin. The revised monitor passed at 160 and 192 baud with minimum margins of 14.6 and 15.9 dB.

These checks used the [local fixture paths](testing.md#full-test-matrix), Hamlib and the two native libraries.

```sh
swift build
swift run ChromaSDRTests
swift build -c release
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='RTL oscillator' swift run -c release ChromaSDRTests
out="$PWD/dist/validation/lo-76c4fd6"
CHROMASDR_SOAK_RTL_HZ=107500000 scripts/test-matrix.sh --bin-dir .build/release --hardware 60 --logs "$out/matrix"
export CHROMASDR_ADSB_IQ_TEST="$PWD/dist/validation/generic-4e0d794/modes1.bin"
export CHROMASDR_AIS_IQ_TEST="$PWD/dist/validation/generic-4e0d794/ais/helsinki-12s.sigmf-data"
export CHROMASDR_UAT_IQ_TEST="$PWD/dist/validation/tracking-2189256/uat-2048000.sigmf-data"
export CHROMASDR_PD120_AUDIO_DIR="$PWD/dist/validation/tracking-2189256/pd120"
for filter in 'AIS remodulated Helsinki harbor' 'SSTV PD120 replay ARISS' 'aviation UAT remodulated' 'aviation recorded dump1090'
do
  CHROMASDR_TEST_FILTER="$filter" .build/release/ChromaSDRTests
done
codesign --verify --deep --strict --verbose=2 dist/ChromaSDR.app
```

## RTL oscillator tracking

On December 21, 2026 a local R820T/2 with a 28.8 MHz reference and librtlsdr 0.9git ran an oscillator experiment at 325 MHz. A separate Pluto recorded the antenna input. The oscillator stayed near 325 MHz while the receiver checked its fundamental and several harmonics. These tests establish a frequency relationship at this setup. They do not measure radiated power, range or spectral purity.

The tuner locked for 15 combinations of three positions and five gain settings. The driver cache gave a divider of eight and 109.86328125 Hz steps. With a 3.57 MHz intermediate frequency the middle tuner setting was 321.430 MHz. The calculated PLL frequency was 324,999,975.59 Hz. Only status registers are live in this driver. The independent Pluto measurements below provide the RF evidence.

| Requested oscillator offset | Calculated PLL frequency | Observed offset from 1,300 MHz |
| --- | --- | --- |
| −2,900 Hz | 324,997,119.14 Hz | −8,918 to −8,912 Hz |
| 0 Hz | 324,999,975.59 Hz | +2,510 to +2,512 Hz |
| +3,700 Hz | 325,003,710.94 Hz | +17,450 to +17,455 Hz |

Pluto tuned 250 kHz above the fourth harmonic at 62 dB gain. The three positions repeated in three orders. All nine moved as predicted. The fit against four times the configured PLL frequency gave a common +2,608.90 Hz offset and a 2.06 Hz RMS residual. This offset includes the difference between the radios’ clocks. The three-position detector reported +43.0 dB contrast. With Pluto 250 kHz below the fourth harmonic at 56 dB gain all nine peaks still moved in the same direction, at least 25.15 dB above the strongest closed-device control. The fixed-bin test failed on that repeat because the offset moved by about 100 Hz across the trials. The independent peak fit had a 41.98 Hz RMS residual. The second and third harmonic tests were inconclusive. The eighth harmonic capture clipped and was excluded.

The [randomized pair test](hardware-setup.md#check-the-rtl-tuner-oscillator) recorded 64 half-second positions plus eight closed controls. It estimated offset, drift and bandwidth on 16 training pairs and evaluated the 16 remaining pairs independently. With a 1,300.190 MHz receiver setting, seed 81321 and 56 dB gain, all 16 held-out bits decoded correctly. Unmasking them returned `OK`. The respective low and high tones were 30.66 and 32.02 dB stronger than the same frequencies when the other position was selected. The one-sided randomization probability was 1/65,536. With the RTL closed throughout, 6/16 bits agreed and the message check failed.

At the fundamental, the same receiver at 325.210 MHz and 68 dB gain recovered 5/16, 7/16 and 10/16 held-out bits with default gain, maximum mixer gain and maximum LNA gain, respectively. None passed. A second test summed both expected lines in a +600 to +700 Hz window determined from the fourth harmonic. Correct pair counts were 9/32, 17/32 and 12/32. The [earlier fixed line](#rtl-oscillator-experiment) near 324.99256 MHz also appeared in direct sampling mode with the tuner in standby. A small shift took it outside a narrow search window. Its presence alone is insufficient to identify the oscillator.

### Messages from the native controls

In the signed app, **Receiver → RTL Oscillator…** and the button under **RF Input** opened the same controls for the local tuner. With the RTL receiving, **Stop Receiver** released it before sending. The [Pluto monitor](hardware-setup.md#receive-an-app-message-with-pluto) used 1,300.250 MHz, 56 dB gain and 2,097,151 samples/s. It received the symbol duration, nominal frequency and harmonic. It estimated frame start and common frequency offset from the recording and had no access to the text or the sender's clock.

| App action | Symbol duration | Observation on Pluto |
| --- | --- | --- |
| Three positions | 250 ms | Found all three positions with 33.7 dB minimum margin |
| FSK text `RF7` | 250 ms | 48 symbols in 12 s, CRC passed, 31.3 dB minimum margin |
| FSK text `π` | 500 ms | 40 symbols in 20 s, CRC passed, 29.1 dB minimum margin |
| FSK text `LO` | 250 ms | 40 symbols in 10 s, CRC passed, 28.9 dB minimum margin |
| Idle RTL | — | No matching preamble in 14 s |
| Stop during `RF7` | 250 ms | CRC failed after interruption at 18 of 48 symbols |

All complete runs had zero clipped components. Margin compares the strongest and second strongest candidate positions at the weakest decision. The common offset was +2,496 Hz. The weakest winning tones in `RF7`, `π` and `LO` exceeded baseline by 36.2, 32.5 and 32.8 dB, respectively.

As a separate check, the monitor looked for consecutive 31.25 ms blocks exceeding baseline by 20 dB in either FSK band within +2.4 to +2.8 kHz of the predicted positions. It found 384 consecutive blocks for `RF7`, 640 for `π` and 147 in the interrupted recording. The last 13.28 s after the interruption had no further qualifying pair. This measurement covers only those bands. The app accepted another normal RTL receiver start and stop after cancellation. Replaying the saved spectra offline decoded all three complete messages, found all three test positions and rejected the interrupted and idle controls.

### Oscillator shutdown and release checks

With the first modal sheet open, ⌘Q left the app running until the entire frame had played. The receiver now owns a utility panel. In the final signed build, `LO` ran for the expected 320 blocks at 250 ms per symbol. On a second run at 500 ms, pressing ⌘Q during symbol 6 of 40 exited the app. The receiver found 92 active blocks (2.875 s) and 580 more blocks (18.125 s) without a qualifying pair. The interrupted message had no complete preamble. Both receivers reopened together for ten frames each with zero queue drops and zero gaps. The Pluto TX gain read −89.75 dB and the four DDS sources read zero.

The release matrix passed 1,123 distinct Swift cases, including 1,101 in the first stage with UI enabled, and all auxiliary checks. The four filtered debug runs passed 12/12, 46/46, 13/13 and 8/8 respectively. The tests overlap. The matrix used the [fixture environment](testing.md#full-test-matrix) and the hardware checks ran separately.

```sh
swift build
for filter in 'RTL oscillator' 'RTL' 'transmitter' 'receiver UI'
do
  CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER="$filter" swift run --skip-build ChromaSDRTests
done
swift build -c release
scripts/test-matrix.sh --bin-dir .build/release --logs dist/validation/lo-2bd8a24/matrix
scripts/build-app.sh
codesign --verify --deep --strict --verbose=2 dist/ChromaSDR.app
.build/release/ChromaSDRProbe --parallel --frames 10 --seconds 3
```

## Integrated automation and audio checks

On December 21, 2026 the release matrix passed 1,111 distinct Swift cases and the auxiliary checks. The first stage passed 1,089/1,089 with the offscreen UI. The other stages included archived RDS, AX.25 audio and RF, SSTV, radar, file exchange, audio paths, OTA analysis and stress. The local run used the [fixture environment](testing.md#full-test-matrix). The signed app and live tests used the same source revision.

```sh
swift build
for filter in 'script' 'WFM' 'duplex lab' 'noise reduction' 'duplex probe' 'multi-slice stress'
do
  CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER="$filter" swift run --skip-build ChromaSDRTests
done
swift build -c release
scripts/test-matrix.sh --bin-dir .build/release --logs dist/validation/iteration-7d7431f/matrix
scripts/build-app.sh
codesign --verify --deep --strict --verbose=2 dist/ChromaSDR.app
uv run --offline --python 3.12 --with numpy python scripts/rtl-lo-check.py --self-test
```

The six debug filters passed 28/28, 47/47, 35/35, 15/15, 10/10 and 9/9, respectively. These overlap with release coverage. The separate oscillator self-test rejected a fixed line and a mirror and recovered a known moving carrier.

The hardware stages ran separately so the UI could use both radios during offline replay.

```sh
bin=.build/release
"$bin/ChromaSDRProbe" --parallel --frames 10 --seconds 3
CHROMASDR_CONTROL_HARDWARE=both CHROMASDR_TEST_FILTER='control API hardware' "$bin/ChromaSDRTests"
CHROMASDR_SOAK_SECONDS=90 CHROMASDR_SOAK_MODE=wfm CHROMASDR_TEST_FILTER='radio soak hardware' caffeinate -i "$bin/ChromaSDRTests"
"$bin/ChromaSDRStress" --device both --cycles 2 --seconds 2 --record-dir dist/validation/iteration-7d7431f/live26
```

Both probes returned ten frames with zero gaps and no dropped samples. All three live control tests passed. During 90.00 s of simultaneous WFM, the RTL received 183,664,640 complex samples at 107.5 MHz and Pluto received 188,055,552 at 2.4 GHz. Neither stream reported gaps or drops. Both stopped successfully. All four restart recordings verified.

## Python sequences on live radios

On December 21, 2026 the signed macOS app ran a script that queued a retune, ignored SIGTERM and slept. **Stop** ended the process. A new run had a different PID, found the original PID gone and reported the unchanged 100 MHz center. The next script tuned the RTL-SDR to 325.000750 MHz. Automated tests also check process-group cleanup with a sleeping child.

The [console](scripting.md) targeted the second pane, a native Pluto using the antenna profile, 0 dB external pad, Auto shift and a 325 MHz carrier. The first pane monitored the independent RTL-SDR at 2.048 MS/s, manual 43.9 dB, LSB and 70% speaker level. At −30 dB gain and −20 dBFS peak the first run stopped after one burst. The cause was a receiver status callback during ordinary transmitter shutdown. After the fix, two 200 ms sends separated by a 0.7 s wait both reported **TX off verified** and the sequence completed. A separate press of Stop during the first of two four-second streams at −62 dB gain and −40 dBFS peak cancelled the second send. The pane again displayed verified shutdown. The paired receiver tests also cover waiting for reception to resume between consecutive sends.

In the final bundle, the RTL remained tuned to 107.5 MHz with its speaker muted while a second pane received at 325 MHz and a third pane transmitted on the same Pluto. Adjacent 100 and 120 ms carriers at 325 MHz, −54 dB gain and −24 dBFS peak both reported verified shutdown. The two receivers were running afterward. Stop also interrupted a 180 s wait before its send and terminated a second blocked worker. A new Python run confirmed the old process was gone.

Two 2.4 s timed streams at the first gain and peak settings completed. The system speaker recording contained a narrow 384 Hz component during transmission at −94.6 dBFS with an LSB dial of 325.000750 MHz. At 325.001250 MHz the component remained at 384 Hz, at −101 dBFS. A real received carrier would have moved by 500 Hz in the audio. These captures do not establish an independent RF match. A separate libiio read after closing the app showed TX A, −89.75 dB gain, a 325.1 MHz oscillator and all four DDS raw controls zero.

## Automated OTA measurements

The [OTA tool](hardware-setup.md#ota-validation) ran a 200 ms step at 325 MHz with the same TX levels and an RTL at 324.9 MHz, 1.024 MS/s and 43.9 dB gain. Pluto reported a 325,000,000.0625 Hz generated tone and verified shutdown. The external I/Q was contiguous. The best 138 ms coherent candidate was 10.30 dB over background. Quiet windows reached 11.53 dB and the detection threshold was 15.22 dB. The result was inconclusive. The narrow detector is a diagnostic alongside the four-window pass criterion.

The packaged release binaries also ran two 250 ms tests with `scripts/ota-validation.sh --frequency-hz 325000000:0.25:-30:-20 --repeat 2 --rtl-gain 43.9` and the two device serials. Both reported verified shutdown and the same generated frequency. Both external measurements were inconclusive, with coherent peaks of 10.57 and 9.53 dB against quiet maxima of 13.10 and 11.42 dB. The tool returned 2. Device readback after the sequence showed TX A, −89.75 dB and four disabled DDS controls.

## RTL oscillator experiment

The [probe](hardware-setup.md#check-the-rtl-tuner-oscillator) stepped the R820T/2 around a nominal 325 MHz oscillator using −2,900, 0 and +3,700 Hz offsets. Each of three trials changed the order and included pre-open and post-close controls. Pluto independently recorded complex samples at 2,097,151 S/s. Analysis allowed a common ±12 kHz clock error and required all three offsets to exceed the controls, other settings and noise floor by 6 dB in a majority of trials.

| Pluto RX | Gain | Time per position | Tuner dithering | Weakest step | Strongest fixed line relative to 325 MHz |
| --- | --- | --- | --- | --- | --- |
| 325,249,998 Hz | 66 dB | 0.75 s | Default | +0.7 dB | −7,426 Hz at +7.2 dB |
| 325,230,000 Hz | 70 dB | 1.25 s | Disabled | +0.2 dB | −7,428 Hz at +3.8 dB |
| 325,180,000 Hz | 68 dB | 1.00 s | Disabled | +0.1 dB | −7,444 Hz at +6.4 dB |

The fixed line failed the tuning test. A separate comparison across 46,656 relabelings of the first six trials also failed to separate the requested shifts from chance. These results apply to this RTL unit, receiver path and antenna placement. Later [fourth-harmonic measurements](#rtl-oscillator-tracking) tracked the commanded steps. See the [later clock-corrected measurements](#direct-reception-at-325-mhz) for the direct result. Offline fixtures distinguish an offset that tracks the tuner from a fixed line or mirror.

## Music tracking and filter transitions

The [Music profile](wfm-stereo-rds-design.md#music) was compared with release source `7d7431f` on identical RTL I/Q. In addition to two previous 25 s recordings, four fresh 12 s recordings used 1.024 MS/s, manual 32.8 dB gain, automatic bandwidth, two centers at 107.5 MHz and two offset centers at 107.35 and 107.65 MHz. All four demodulated 107.5 MHz. For listening, both versions used 12 dB reduction, −70 dBFS and 0.5 s adaptation. The same five-second passages were level matched to −23 dBFS in 200–2,400 Hz. The centered captures previously sounded mostly like hiss. A voice and rhythm emerged with the new estimator. Vocals were clearer in the earlier music recordings. Hiss and flutter remain. The 97.4 MHz noise control had 0.9998 waveform correlation between versions. None of the local recordings provides a clean reference.

On known signals with −2 dB carrier to added noise, delay-aligned scale-invariant signal-to-distortion ratio in 120–4,500 Hz went from 10.77 to 14.46 dB for remodulated guitar and 12.73 to 15.39 dB for synthetic plucked notes. Attack contrast on the plucks improved from 4.93 to 5.68 dB. At −5 dB it fell from 2.08 to 1.93 dB. The impairment levels describe the reference tests only. Stable clean references stayed unchanged within measurement precision.

On 12 s replays at 10 ms per block, switching Standard → Music → 18 dB → off → Music → Standard produced 6,660 zero output frames on 107.5 MHz and 6,661 on archived Cambridge 96 MHz before the transition fix. Both now produced zero silent frames. Decoder state matched the unprocessed reference at all 1,200 blocks per replay. The Cambridge recording produced 111 groups. No local RDS identity was verified.

In the signed app, the RTL at 107.5 MHz, 1.024 MS/s and 32.8 dB gain produced a 19 kHz peak 13.3–14.6 dB above its neighbors. The panel showed 41 blocks and zero valid groups. Standard and Music were sampled consecutively at the same 70% volume. The 3.58 s Standard clip was mainly static. The 8.62 s Music clip contained a beat and a faint voice under considerable noise. The mute control produced 3.78 s of all-zero system audio, and both unmuted clips had identical left and right channels. Increasing gain to 43.9 dB raised the floor and obscured the program. At 25.4 dB the pilot was weaker. Returning to 32.8 dB brought the pilot back to +13.5 dB. These are sequential observations. Use the level-matched replay above for a comparison on identical input.

## Music at 107.5 MHz

The [Music filter](wfm-stereo-rds-design.md#music) works in live WFM and the I/Q player with **Weak FM** and **Noise reduction** enabled. Standard remains the default. Both used 12 dB reduction, −70 dBFS floor and 0.50 s adaptation. Both local captures used the RTL-SDR at 107.5 MHz with the outdoor antenna, 1.024 MS/s, 32.8 dB manual gain and automatic bandwidth. Each capture contains 25 seconds. The second includes a different vocal and percussion. Neither provided a clean reference or confirmed RDS.

**Live receiver.** In the signed application the 19 kHz meter read +23.3 to +26.4 dB. The RDS panel showed 46 blocks and no valid groups. Music changed the displayed latency from 10.7 to 42.7 ms. A rhythm and singing were audible with hiss, including while the second pane received on Pluto at 325 MHz. A 2.78 s muted check gave zero nonzero output samples. Stopping Pluto left the RTL-SDR active. Both panes subsequently reported a stopped receiver.

**Listening.** The Mac speaker check replayed the first recording from zero at 1×. With playback at 50%, Music measured about 3.6 dB lower than Standard in the overlapping passage. Replaying Music at 80% brought the levels within 0.45 dB. The two output channels matched sample for sample. Singing sounded smoother through the fade. Hiss and a rough low sound remained. The ratio of 3–4.5 kHz to 200–2,400 Hz changed by about −0.43 dB on this passage. The level change alone overstates the improvement. The app volume was restored after the check.

For a repeatable comparison, use `dist/validation/music-06616b2/r20/{signal,fresh}-Standard-Music.wav` locally. Each file repeats seconds 2–8 at 0 and 6.4 s. Standard plays first. Both halves match in 200–2,400 Hz RMS to within 0.002 dB after accounting for the different filter delays. The independent renders used only I/Q. The full recordings gave these changes from Weak FM alone before level matching.

| Capture | Standard 200–2,400 Hz | Music 200–2,400 Hz | Standard 3–4.5 kHz | Music 3–4.5 kHz |
| --- | ---: | ---: | ---: | ---: |
| First song | −3.14 dB | −6.28 dB | −11.64 dB | −14.84 dB |
| Second song | −2.09 dB | −4.75 dB | −10.95 dB | −13.55 dB |
| 97.4 MHz static | −11.85 dB | −17.08 dB | −12.00 dB | −16.75 dB |

**Reference tests.** The trials compared spectral separation, decision-directed Wiener filtering and longer overlapping transforms. The selected version also smooths unreliable I/Q before measuring phase. It protects note attacks and backs off on stable carriers. Local band powers include music and noise. Only the following controlled comparisons use a clean reference.

- Using an independently selected guitar passage remodulated with additive noise, Music improved scale-invariant signal-to-distortion ratio over Standard by 4.41, 3.49 and 0.88 dB at −5, −2 and +1 dB input ratios. The comparison used 120–4,500 Hz after aligning latency. The +4 dB case was unchanged. The Cambridge replay at +1 dB measured 7.96 dB with Music and 7.98 with Standard.
- On 16 synthetic plucked notes at −2 dB, all pitches were detected. Attack contrast rose from 3.95 to 4.93 dB. The clean reference measured 6.79 dB. Two noisy excerpts across 11 rates from 96 to 1,024 kS/s improved in all 22 comparisons. Their clean versions matched within the 120 dB measurement limit.
- The separate RDS path retained the same 202 valid groups, PI C41A and station name BBC Camb on the 20 s Cambridge signal. The release DSP took 1.04–1.22 s to process 25 s of I/Q. The repeated 40 ms blocks measured at most 3.17 ms at the 99th percentile. A heavily loaded build produced one 96.7 ms block. Local reproduction details are in `dist/validation/music-06616b2/core/MEASUREMENTS.txt`.

## Recording tuner and SSTV checks

The native player opened the 3.559 s Cambridge wideband broadcast at 97 MHz, 3.6 MS/s. With WFM at 1×, typing 96.0 MHz identified **BBC Camb** (C41A), 97.2 identified **Cam FM** (CE83) and Shift-Up from 98.4 identified **Radio 1** (C201). Each passed through stereo lock. The previous station cleared between tunes. Clicking the middle peak at 97.199165 MHz recovered CE83 again. Entering 107.5 MHz left the valid tune intact and showed the capture bounds of 95.2–98.8 MHz. The dedicated decoders stayed at the recorded center.

In **Transmitter**, selecting **SSTV · PD120**, choosing an earlier decoded ISS PNG and pressing **Preview** showed the first 4,096 samples. **Save WAV…** produced a 127.01 s, 48 kHz mono PCM16 recording. Opening it with **⌘O → Decode SSTV… → Save PNG…** recovered 640 × 496 pixels with RGB correlation 0.9874 and mean absolute channel error 7.00 of 255 against the selected PNG. This was a local audio round trip with TX off. See `dist/validation/iteration-06616b2/ISS-PD120-Loopback.wav` and `ISS-PD120-Recovered.png`.

The WAV scanner also recovered both archived ISS PD120 recordings, 11,025 Hz ISS Robot 36 audio and 48 kHz ISS and ARISSat-1 audio. Two truncated 19 s clips produced no complete frame. A stereo 44.1 kHz test covers two full frames and a partial third. Scanning past the second image keeps it available to save. In the app, a 2:57.42 WAV containing Robot 36, PD120 and the first twelve seconds of another Robot 36 frame showed both completed images in order. A final **Next Image** kept the PD120 picture and its **Save PNG…** action. The WAV player remained paused at zero.

## Music and recording release checks

`swift build`, `swift build -c release`, `scripts/build-app.sh` and `codesign --verify --deep --strict --verbose=2 dist/ChromaSDR.app` passed. The package build reports missing framework search paths in the installed Command Line Tools. The signed application runs on this Mac.

- With the replay paths in [the handoff](HANDOFF.md#commands) set, `scripts/test-matrix.sh --bin-dir .build/release --hardware 60 --logs "$out/matrix"` passed 1,097 distinct Swift cases including all 1,071 default and UI tests. All auxiliary checks passed. The 60.002 s simultaneous WFM interval had 122,290,176 RTL samples at 107.5 MHz and 125,239,296 Pluto samples at 2.4 GHz, zero indexed gaps and zero queue drops. Both stopped. The two-cycle recording check passed.
- After preserving the last complete image through a truncated final frame, `scripts/test-matrix.sh --bin-dir .build/release --logs "$out/matrix"` passed 1,093 distinct cases including the same 1,071 default and UI tests. The hardware stage was separate. The release Core object used for the audio measurements matched the final build byte for byte.
- For focused debug checks use `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER="$filter" swift run --skip-build ChromaSDRTests` after building. The filters passed for WFM denoising (7), noise reduction (15), WFM (44), playback (46), recording UI (3), playback tuning (2), TX signal (29), PD120 (5), SSTV WAV (2) and multi-slice stress (8). The groups overlap.
- The [four-channel stress check](multi-device-design.md#two-channels-per-radio) now reports timing and audio for each radio. With builds running, two 35 s cycles completed with minimum per-cycle throughput of 98.41% on RTL-SDR and 98.80% on Pluto. With the compiler idle, the same command at two 75 s cycles produced 74.571 and 74.430 s of overlapping delivery. Both RTL channels received all 14,519 buffers (475,758,592 samples at 3.2 MS/s), and both Pluto channels received all 28,112 (460,587,008 samples at 3.072 MS/s). Minimum throughput reached 99.08% and 99.94% respectively. See `finaldual.json`. No host gaps or drops appeared. This measures host delivery and demodulation. Neither radio supplies a hardware counter for earlier USB losses.

Local logs and the WAV loopback checks are in `dist/validation/iteration-06616b2/`.

## Weak FM noise reduction

The [outdoor RTL recording](#listening-and-signal-attribution) lets both versions process identical input. The receiver used WFM, **Weak FM** and **Noise reduction** at 12 dB with a −70 dBFS floor and 0.5 s adaptation. The baseline was `af62777`. Its full-band estimator was limited by the floor in all 4,686 frames. The [revised estimator](wfm-stereo-rds-design.md#noise-reduction-for-narrow-fm-audio) works inside the audible band and uses the stability of the incoming FM carrier to adjust suppression.

- **Local reception.** At 107.5 MHz the updated filter reduced power by 11.64 dB in 3–4.5 kHz and by 3.12 dB in 200–2,400 Hz. The higher band fell by 8.52 dB relative to the lower band. The vocal was easier to follow, with some hiss and low rumble remaining. These are changes in band power. There is no clean local reference for an absolute SNR measurement. At 97.4 MHz the noise-dominated 200–2,400 Hz band fell by 11.85 dB. No programme emerged.
- **Listening comparison.** `RTL-107.5MHz-Denoise-Before-After.wav` repeats seconds 2–8 from the same I/Q at 0 and 6.4 s. The first pass uses the baseline and the second uses the revised filter. After compensating for the 512-frame filter delay, the two passages match in 200–2,400 Hz RMS to within 0.003 dB. `RTL-107.5MHz-WFM-Weak-Denoise.wav` compares WFM, Weak FM and Weak FM with noise reduction. `RTL-107.5MHz-WeakFM-NR12.wav` contains the full revised output. These files and `denoise/optimized/` are local to `dist/validation/integration-2189256/outdoor/`.
- **Controlled replay.** For the [Cambridge mixtures](wfm-stereo-rds-design.md#controlled-reception-tests), compare the 200–2,400 Hz output with the same demodulator playing the clean programme. Scale-invariant signal-to-distortion ratio improved by 0.55, 1.58 and 1.57 dB at −5, −2 and +1 dB programme-to-background power respectively. For +4 dB and stronger signals the difference stayed within 0.01 dB. These recordings were used during tuning. See `denoise/cam/optimized/report.log`.
- **App controls.** At 107.5 MHz with the same receiver settings, **Processing → Noise reduction** showed 12 dB, −70 dBFS and 0.50 s. The live signal was fainter on this pass. Hiss fell, but the voice remained muffled. For a direct comparison, open the outdoor SigMF recording, pause, enable Audio and WFM, choose Weak FM and rewind to zero. Play at 1×, then rewind and repeat with Noise Reduction checked. Both passes used the built-in 48 kHz speakers at 50% player volume. In seconds 2–8 of the captured macOS output, the 3–4.5 kHz band relative to 200–2,400 Hz fell from −10.02 to −18.53 dB. The melody and sung vocal remained audible. Residual rumble and flutter were noticeable.
- **Known input.** A modulated tone mixed with band-limited noise improved from 4.42 to 12.15 dB SNR with 0.09 dB tone loss. A changing, harmonically rich test sound improved from 1.82 to 6.97 dB SNR with 1.77 dB of signal loss. An unmodulated noisy RF fixture gave 12 dB attenuation. A clean synthetic FM carrier produced the same audio to six decimal places of relative RMS error over the last 9,600 frames after latency compensation.
- **Continuity.** The same two seconds of each local recording gave identical audio with 32,768 and 5,231 complex samples per block. Bypassing noise reduction reproduced the prior Weak FM samples. I/Q playback now clears old audio and demodulator state on seek and processes the first valid block after a gap. With both switches on at 1×, the 25 s SigMF capture took 25.078 s through the playback worker and a timed sink. The offline AVAudioEngine render matched all 1,200,001 receiver frames on both channels. No gap occurred between the 625 submitted blocks.

### Final release checks

The release matrix passed 1,059/1,059 default and UI cases and 1,085 distinct Swift cases overall. All auxiliary checks passed. During 45.004 s of overlap the RTL-SDR delivered 92,078,080 samples at 107.5 MHz and Pluto delivered 94,601,216 at 2.4 GHz. Both receivers stopped with zero indexed gaps or queue drops. This stage tests concurrent streaming. The listening checks above exercise the filter.

With the [test fixtures](testing.md#full-test-matrix) exported, run

```sh
swift build -c release
caffeinate -i scripts/test-matrix.sh --bin-dir .build/release --hardware 45 \
  --logs dist/validation/integration-2189256/matrix
scripts/build-app.sh
codesign --verify --deep --strict --verbose=2 dist/ChromaSDR.app
swift build
for filter in 'WFM denoising' 'noise reduction' 'recording UI' 'playback' 'WFM'; do
  CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER="$filter" caffeinate -i swift run --skip-build ChromaSDRTests
done
```

The five debug filters passed 3/3, 14/14, 3/3, 45/45 and 38/38 respectively. These sets overlap. The release logs are in `dist/validation/integration-2189256/matrix/matrix.93aoDhiu/`. The ad hoc signature verified. Executable SHA-256 is `984c937c81f99846b624a647c2184ae4a151db56c884371cc0f9c4de05472f6b`.

## Weak FM playback

Open the [outdoor 107.5 MHz capture](#listening-and-signal-attribution) in the [I/Q player](recordings-browser.md#compare-weak-fm-audio). At 1×, select WFM and compare the same interval with **Weak FM** off and on. Mono audio makes the sung vocal easier to follow under the hiss. Independent demodulation of the same radio samples correlated 0.525 with regular WFM and 0.856 with Weak FM over 200–2,400 Hz.

Timing the 25 s recording exposed a playback defect. Waiting a full chunk after each read added file and DSP overhead to the target time. At 1× the optimized worker took 30.368 s. A timed audio sink predicted 5.304 s of gaps even though it received all 625 buffers. The player now schedules from a monotonic clock and can queue up to 80 ms ahead after starting the renderer.

The revised 1× Weak FM replay took 25.048 s, including about 47 ms of startup. At 0.5×, 2× and 4× it took 50.086, 12.531 and 6.265 s. In the packaged app the Mac speaker output carried the song continuously after startup and the player reached 25.00/25.00 s. Every stereo frame matched the live receiver pipeline and the AVAudioEngine offline render. The timed sink measured zero gaps, including a separate run that added 22 ms of delay to every fourth UI update. Local logs are in `dist/validation/integration-2189256/outdoor/player/revised-*.log`.

## Outdoor FM and integrated receiver checks

On December 21, 2026, shortly before and after 01:00 local time, the RTL-SDR used the antenna outside the window. **107.5 MHz** yielded a song with audible vocals and accompaniment under hiss. At **97.4 MHz** repeated tests produced static. Neither frequency yielded a verified PI, station name or RadioText. The tests cannot establish the station schedule or isolate the effect of moving the antenna.

### Listening and signal attribution

1. In the app, mute the speaker, enable the receiver’s UDP audio on loopback, then unmute and mute again. Check the two sources separately. An earlier system recording contained unequal left and right samples on 47,993 of 48,000 frames with mono Weak FM selected. That recording cannot establish the origin of the piano sound. During the new check, muting silenced the Mac output and left the receiver stream active. The two UDP channels were identical.
2. At 97.4 MHz, 2.048 MS/s and 49.6 dB, the isolated stream measured −10.66 dBFS RMS in WFM and −19.17 dBFS with **Weak FM** while the speaker was on. Relative to 300–3,000 Hz, energy in 3–10 kHz fell 2.60 dB. The result was quieter hiss. At 32.8 dB the app was also tuned to 88.8, 95.65, 98.45, 101.8, 101.85, 101.9 and 107.5 MHz. Static and pulses dominated those short intervals. The higher level at 101.85 was mainly below 300 Hz.
3. The initial outdoor sweep covered 421 distinct frequencies at 50 kHz spacing from 87 through 108 MHz. Across 17 raw I/Q captures totaling 68.8 s, native and independent decoders produced zero complete RDS groups. The recorded positive control produced 227. At 107.5 MHz the first four-second pilot was about 10 dB weaker relative to the 17–21 kHz spectral median than on December 18 at the same gain, rate and 107.25 MHz LO. At 97.4 MHz channel power was below its neighbors with automatic gain, 32.8 dB and 49.6 dB.
4. For the best repeat, set **WFM**, **Weak FM**, **107.500000 MHz** at the receiver center, **1.024 MS/s**, **32.8 dB** manual gain and automatic tuner bandwidth. Leave squelch open. A fresh 25 s capture comprised 25,600,000 complex samples. The native decoder produced 1,200,001 frames at 48 kHz. The local WAV contains one of its two identical channels, without Mac audio. Replaying those same samples through the app’s RTL input guard, receiver processor, default −85 dBFS squelch and an offline audio renderer yielded a bit-for-bit match on both channels with zero dropped frames. The song was audible in this repeat and in multiple four-second captures. Separate six-second checks at 90.1, 91.9, 95.65, 97.4 and 101.85 MHz with matching settings yielded noise.
5. Independent phase demodulation of that same 25 s recording correlated 0.856 with the native audio in the 200–2,400 Hz band. Tuning the same samples to 107.3 and 107.7 gave 0.173 and 0.186. A peak at 18,999.4 Hz persisted across all five five-second windows at 31.1–34.5 dB above the spectral median. Both neighbors stayed below 10 dB. The native stereo and RDS decoders remained unlocked. The local comparison file `FM-neighbor-check.wav` plays 107.3, 107.5 and 107.7 MHz in that order. It uses the same interval (7.75–12.45 s) of each independently demodulated and level-matched output.

A second live app check used the best repeat settings. The speaker carried faint music under hiss. The app showed a 19 kHz peak of +22.6 to +27.0 dB with zero complete groups. Two macOS output samples matched simultaneous loopback UDP audio from ChromaSDR. Comparing RMS in aligned 100 ms intervals gave correlations of 0.99998 over 3.0 s and 0.99946 over 2.7 s. The speaker-to-UDP amplitude ratios were 0.7000 and 0.6999 at a speaker setting of 70%. The muted control had zero peak amplitude. The app stopped reception and disabled UDP afterward.

Four fresh driver handles reproduced a bandwidth warning. Setting automatic bandwidth with a 0 Hz center returned −1 and an unlocked tuner. After tuning 97.4 or 107.5 MHz, the driver locked and returned success with 950 kHz at 1.024 MS/s and 1.953 MHz at 2.048 MS/s. Forcing 290 kHz degraded 107.5 MHz audio. Restoring automatic bandwidth restored audible vocals. The raw power contained an 8 kHz pattern and harmonics at both sample rates. Its physical source is unknown.

Local evidence is under `dist/validation/integration-2189256/outdoor/`. See `rf-summary.json`, `udp-summary.csv`, `bandwidth/crosscheck.log`, `RTL-107.5MHz-32.8dB-WeakFM-PCM.wav` and `bandwidth/program_107500000_1024000_328.cu8`. The app’s SigMF reader verified all 25.6 million samples of `RTL-107.5MHz-32.8dB.sigmf-meta` and its adjacent data file against the native unsigned-byte conversion, including the final file checksum. The raw file SHA-256 is `3c27c22103e7bdd1059333784252e46b9728544de527806b0b48661cd12f91bd`.

### Earlier application and regression checks at 3b915af

- The receiver’s [weak RDS benchmark](wfm-stereo-rds-design.md#weak-signal-recovery) improved from 3 to 158 complete groups at +16 dB. Across the four strongest test mixes all 613 groups matched the clean reference. The packaged app also played the +16 dB mix over rtl_tcp at 2.048 MS/s. It showed PI `C41A`, PS `BBC Camb` and 132 groups, including 69 repaired groups and 92 repaired blocks. RadioText remained blank. Retuning to an empty channel cleared the station. The Cambridge programme came from a recording.
- With the real RTL-SDR connected through rtl_tcp on loopback, the receiver retuned from 107.5 to 97.4 MHz. With USB access withheld, an isolated bundle offered device refresh, remote connection and recording playback. The empty transmitter pane also opened **Connect Radio…** for a SoapySDR device.
- Two UAT replays at 2.048 and 2.4 MS/s each yielded 439 reports from 23 addresses. Beast TCP and AIS NMEA UDP were checked on loopback. For the [PD120 replay](sstv-pd120.md), the app at 4× speed showed previews at 146, 198, 426 and 490 rows, then **Frame complete** at row 496. The exported PNG measured 640×496. Both workflows used remodulated recordings.
- The debug suite passed 1,027/1,027. The [release matrix](testing.md#full-test-matrix) passed 1,051/1,051 in its first stage and 1,077 distinct Swift cases overall, plus all auxiliary stages. This included Hamlib, offscreen controls, recorded signals, audio output, stress, live control and recording. Both radios sustained WFM concurrently for 130.007 s with zero indexed gaps or host queue drops. The RTL-SDR at 107.5 MHz delivered 266,076,160 samples and native Pluto at 2.4 GHz delivered 272,891,904. Both stopped.

With the fixture variables from the matrix log exported, the verification commands were

```sh
swift build
caffeinate -i swift run --skip-build ChromaSDRTests
swift build -c release
scripts/build-app.sh
caffeinate -i scripts/test-matrix.sh --bin-dir .build/release --hardware 130 \
  --logs dist/validation/integration-2189256/matrix
codesign --verify --deep --strict --verbose=2 dist/ChromaSDR.app
```

The local run directory is `dist/validation/integration-2189256/matrix/matrix.5weELn78/`. See `commands.log` for fixture paths and `soak.log` for per-device counts. The signed executable SHA-256 is `c4a87e9d60158defe513a4fbd45e7666c7c044ce3e51b1cd19eda05725d93810`.

## Plugin radio and speaker checks

On December 19, 2026, the packaged app used an isolated [SoapySDR 0.8](hardware-setup.md#soapysdr) runtime with SoapyRTLSDR and [SoapyPlutoSDR](https://github.com/pothosware/SoapyPlutoSDR). The Pluto module used [libiio 0.26](https://github.com/analogdevicesinc/libiio/releases/tag/v0.26) and [libad9361-iio 0.3](https://github.com/analogdevicesinc/libad9361-iio/releases/tag/v0.3) without replacing the system IIO framework. The release app does not bundle these plugins. Local logs and test builds are in `dist/validation/integration-2189256/`.

- **Receive.** At 2,097,152 S/s, the Pluto plugin delivered 4,194,304 samples across a retune from 1090 to 325.25 MHz with one expected discontinuity and zero queue drops. Readback was 325,249,998 Hz and 2,097,151 S/s. A real parallel probe confirmed the same rate rounding on native Pluto. An exact equality check rejected that rate on the first timed run. Native validation now allows 1 S/s and 2 Hz of rounding on Pluto.
- **Transmit.** In the connection sheet the Pluto plugin reported 70–6000 MHz on both channels. The native board reported 325–3800 MHz. With the plugin, Auto would have put the oscillator at 324.9 MHz. The operator entered −100 kHz to keep it at 325.1 MHz for a 325 MHz carrier. The displayed driver gain of 59 corresponded to −30 dB hardware gain. The antenna, pad, digital peak and RTL-SDR settings matched the third [native burst](#three-pane-radio-test).
- **Speaker.** A 250 ms CF32 burst in the app yielded a 1,324–1,325 Hz beat in the RTL receiver’s macOS audio at a 325.000750 MHz LSB dial. The peak was −85.2 dBFS in a 167 ms Hann window. The same bin was typically below −100 dBFS outside the burst. The inferred 324,999,425–426 Hz carrier agrees with native transmission. Readback after driver shutdown confirmed TX A, −89 dB and all four DDS raw values zero. Neither frequency nor power was calibrated independently.
- **CS16 retest.** On December 21 an isolated copy of the packaged app sent a 250 ms burst at 325 MHz using the plugin’s preferred CS16 format. The UI reported driver shutdown. Hardware readback showed port A, 325.1 MHz LO, 2,097,151 S/s, −89 dB and all four DDS values at zero. The independent RTL audio did not yield a clear beat for this burst. The earlier CF32 measurement remains the plugin carrier check. A final native preflight with no burst restored −89.75 dB. Separate IIO reads confirmed the gain and four zero DDS outputs.
- **Shutdown wording.** The first test build showed “TX off verified” after generic driver shutdown. The driver can confirm closing the stream. The UI now distinguishes that result from hardware verification.
- **Tracking.** A test orbit using the Vanguard verification elements with a shifted epoch and recomputed checksum at a 40° N, 75° W test station predicted a pass and started RTL reception. The displayed correction moved from −954 to −942 Hz while the downlink stayed at 325.000750 MHz. One manual 25 kHz tuning step ended tracking. The test used live receiver input and a synthetic orbit. No satellite signal was claimed.
- **Scheduling.** An active schedule over 97.3–97.5 MHz at 100 kHz spacing stepped the RTL through three WFM channels. Stop Scan kept it listening. Normal and Weak FM speaker audio at 97.4 MHz and 49.6 dB gain were both dominated by noise. Narrowing the audio changed the hiss without yielding intelligible content.

### Controlled WFM and metadata

Two six-second one-shot WAV sends at 325 MHz with native Pluto used six distinct tones, PI `CAFE`, PS `CHROMA`, RadioText `ChromaSDR`, 75 kHz deviation, zero I/Q shift and −20 dBFS digital peak. At −43 dB with the Pluto monitoring itself, and at −30 dB with the RTL-SDR feeding the Mac speakers, the receiver did not recover the tones or a valid RDS group. USB delivery averaged 2.100 and 2.095 MS/s respectively. Both stopped at EOF. Separate IIO readback after the second send confirmed −89.75 dB and all four DDS outputs zero. A narrow carrier is detectable over the same path. A further native six-second attempt used a 325.25 MHz LO and −250 kHz shift at both ends. Pluto’s 200 kHz channel measured −79.8 dBFS before and −80.0 dBFS during the send, with no recovered RDS. These were readings from the old normalization. The current native Pluto path scales the board’s signed 12-bit RX codes by 2,048 instead of 32,768, raising indicated levels by 24.08 dB. The 16-bit TX scale stays unchanged. Recheck absolute thresholds against the new scale.

### Traffic and tracking fixtures

The UAT fixtures use 439 recorded downlink payloads from [dump978](https://github.com/mutability/dump978/blob/master/sample-data.txt.gz), regenerated check symbols, CPFSK, an 18 kHz offset and noise. They cover 23 distinct addresses in 4.39 seconds. Test both 2.048 and 2.4 MS/s with `CHROMASDR_UAT_IQ_TEST` pointing at the corresponding SigMF data file under `dist/validation/tracking-2189256/`. These are controlled demodulation tests. Off-air reception requires a suitable local signal.

Pass prediction tests use published [Vallado verification vectors](https://celestrak.org/publications/AIAA/2006-6753/) including a deep-space case. For the comparison pass, the standalone calculation agreed with Skyfield 1.55 to 0.001° in look angles, 0.01 Hz in Doppler and 0.2 s in event times.

## Three-pane radio test

On December 18, 2026, the operator confirmed an antenna path at a site cleared for 325 MHz. In the actual packaged app, **Transmitter → Carrier → Burst** was set to **325.000000 MHz**, automatic I/Q shift, 0 dB external pad, −30 dB TX gain and −20 dBFS peak. The Pluto oscillator was at 325.100000 MHz with a −100 kHz baseband shift. Only the independent RTL receiver fed the speaker. It used LSB, 2.048 MS/s and zero LO trim. The small intentional receive offsets put the carrier in the audio passband.

The first two clicks used `4e0d794`. The third used the integrated multi-pane build (executable SHA-256 `51b78d51422c2cfcd75e90f9a2b4a4dec8a317345e1523c7841b48bc736e90da`). The three visible views were RTL RX, Pluto RX and Pluto TX. The two receiver panes showed running streams during the burst. Closing TX left both receivers available. Stopping Pluto reception left the RTL running. Duplex transitions can briefly interrupt Pluto reception.

| Burst | RTL dial in MHz | RX gain | Speaker beat | Inferred RF in Hz | Before / during / after at that beat in dBFS |
|---|---:|---:|---:|---:|---:|
| 200 ms | 325.000500 | 43.9 dB | 1,101 Hz | 324,999,399 | −111.6 / −88.9 / −108.9 |
| 200 ms | 325.001500 | 49.6 dB | 2,091 Hz | 324,999,409 | −108.4 / −90.5 / −113.8 |
| 250 ms | 325.000750 | 43.9 dB | 1,325 Hz | 324,999,425 | −111.7 / −83.7 / −118.5 |

These are narrowband measurements of macOS speaker output with 138 ms analysis windows for the first two clicks and 180 ms for the third. The audio was faint. Subtract the measured beat from the LSB dial to estimate the received carrier. Moving the dial by 1,000 Hz moved the beat by 990 Hz. The estimated RF stayed within a 26 Hz span. That result rules out the old +100 kHz placement error. The remaining −575 to −601 Hz is a relative difference of roughly −1.8 ppm. Neither clock was calibrated against an external reference. These estimates cannot establish 0.1 Hz accuracy or identify which clock is in error.

The Pluto monitor estimates were 325.000001, 324.999999 and 325.000008 MHz. The app verified TX off. Separate IIO reads after the first pair and after the third burst confirmed port A, −89.75 dB gain and four DDS raw values of zero. The oscillator can remain tuned with TX off. After the port handling changes, another hardware preflight at the same settings preserved port A, returned `tx_readback_tone_hz=325000000.0` and `tx_burst=false`, and shut down.

### Input and coverage checks

- With the RTL running, selecting Direct Q displayed its 0–28.8 MHz span. At 7.1 MHz the warning cleared. The dial retained 325.000750 MHz with a warning, then switching to the R820T/2 tuner displayed PLL lock. Its native API did not report a numeric tuner range.
- Pluto reported RX A_BALANCED and TX A, both spanning 325–3800 MHz. Entering 324.98 MHz on each retained the value with a caption. The TX control stayed enabled. The three bursts above used only the requested 325 MHz.
- In a single Auto Q session, returning to 97.4 MHz from 7 MHz initially failed. The driver had switched back to the tuner and attempted the old frequency. After a bounded retry on confirmed input change, the single-open probe succeeded in both directions with one retune discontinuity and no queue drops. The rebuilt app switched from 100 to 7 to 97.4 MHz without pressing Stop. The input label changed from tuner to Direct Q and back to R820T/2 with PLL lock.
- For SoapySDR, an isolated build of 0.8.1 with SoapyRTLSDR first failed on unresolved module symbols. Loading the runtime with global symbol visibility fixed it. With `driver=rtlsdr`, channel 0 reported RX 0–1764 MHz. At 97.4 MHz and 2.048 MS/s the probe received 4,194,304 samples with zero gaps or queue drops. In a separate copy of the packaged app configured for that local runtime, **Read Capabilities** showed the same range. The 100 kHz grid advanced from 100.0 to 100.1 MHz, Skip advanced to 100.2 MHz and Stop Scan kept the plugin stream listening at 100.4 MHz.

## Traffic reception

On the live RTL, **Tune & Start** selected 1090 MHz at 2.048 MS/s. No CRC-valid DF17 messages appeared. An independent 45-second rtl_adsb check also yielded no verified DF17 frames. **Listen AM** changed to 118.025 MHz on 25 kHz spacing and turned off ADS-B. With 8.33 kHz spacing, channel 118.035 tuned 118.033333 MHz. A separate live run combined a 162 MHz RTL stream at 2.048 MS/s and 1090 MHz Pluto reception at 2.097152 MS/s. These checks establish real tuning and decoder selection. They do not demonstrate local aircraft identification or voice reception.

- The [dump1090 modes1 capture](https://github.com/antirez/dump1090/blob/master/testfiles/modes1.bin) contains 713,736 unsigned I/Q bytes at 2 MS/s. The decoder test verified 142 DF17 frames. For SigMF playback each byte was XORed with 128 and labeled `ci8` at 1090 MHz. The packaged player selected ADS-B and showed 142 frames, ICAO 4D2023, AMC421, 20,025 ft and 371 kt. Selecting the plot marker reported 36.97064°, 13.85113°.
- The [Helsinki AIS example](https://github.com/freerange/ais-on-sdr/wiki) is a two-channel discriminator recording. The 12-second test remodulated it into complex I/Q at 162 MHz. The packaged player selected AIS. Its final count matched the decoder test with eight valid reports on A and six on B for seven distinct vessels. The plot showed seven markers. Selecting 230991740 returned 60.16971°, 24.97457°. This checks decoding and tracking using recorded traffic. It cannot establish local marine reception or provide an RF sensitivity measurement.

### Playback and multi-device regression checks

On December 19, opening I/Q with Return in the native file picker triggered a SwiftUI accessibility cycle. It reproduced with two streams, with an idle receiver and with a 48 kS/s control file. The file panel now attaches to the active window. On the next main-loop turn a dedicated AppKit sheet hosts playback. A second issue caused Escape to close the entire player from inside a position plot. The active view now owns the cancel shortcut.

In the final packaged app the RTL was receiving AIS at 162 MHz and the Pluto was receiving ADS-B at 1090 MHz. Opening the aircraft file with Return produced 142 verified frames. One Escape closed the plot. A second Escape returned to both running receivers. The live lists still showed zero verified frames and zero vessels. Space stopped Pluto alone. Closing its pane preserved RTL reception. After stopping RTL, the 48 kS/s control file opened on Robot 36 and closed normally. The final binary and the release build had matching Mach-O UUIDs. The executable in the signed bundle had SHA-256 `74e831eb6656435cecff1a6ce911de2efb8d8219722831d06315f5a733c9c33f`.

A separate release run used `CHROMASDR_TEST_FILTER='radio soak hardware' CHROMASDR_SOAK_MODE=wfm CHROMASDR_SOAK_SECONDS=90 CHROMASDR_SOAK_RTL_HZ=97400000 caffeinate -i .build/release/ChromaSDRTests`. The radios overlapped for 90.006 s. RTL at 97.4 MHz processed 183,762,944 complex samples, Pluto at 2.4 GHz processed 188,235,776 and both stopped normally. Both reported zero indexed gaps and zero host queue drops. No stereo lock or RDS group was recovered. In a separate SoapyRTLSDR retune from 97.4 to 100 MHz, the release probe recorded 786,432 samples with one retune discontinuity and zero queue drops.

### Release verification

- `swift build`, `swift build -c release`, `scripts/build-app.sh` and `codesign --verify --deep --strict dist/ChromaSDR.app` passed on the Command Line Tools installation. Linker warnings referenced missing full-Xcode search directories.
- The release test executable passed **1,013/1,013**, including offscreen UI, Hamlib, the aircraft and vessel recordings and two new tests checking playback through macOS accessibility. One earlier run failed the native push-to-talk startup test during other GUI work. It passed four isolated reruns and both subsequent full runs with the focus-loss stop behavior intact.
- The following invocation uses the locally prepared [traffic vectors](#traffic-reception) and the locally built Hamlib tool. No driver plugins or test vectors are bundled with the app.

```sh
out="$PWD/dist/validation/generic-4e0d794"
CHROMASDR_ADSB_IQ_TEST="$out/modes1.bin" \
CHROMASDR_AIS_IQ_TEST="$out/ais/helsinki-12s.sigmf-data" \
CHROMASDR_HAMLIB_RIGCTL=/tmp/ChromaSDR-full-4101420/hamlib-4.7.2/tests/rigctl \
CHROMASDR_UI_SMOKE=1 .build/release/ChromaSDRTests
```

## Carrier frequency verification

On December 18, 2026, the packaged build at `1828d7b` opened **Carrier** with TX LO 325.000000 MHz, an I/Q offset of +100 kHz and a 325.100000 MHz target. Preview read 325.100096 MHz. Manually setting the offset to zero changed the target to 325.000000 MHz and Preview to 325.000256 MHz. The first error came from the default offset. The second came from treating a discrete FFT sample as the midpoint of a frequency interval. A 4,096-point transform at 2,097,152 S/s has 512 Hz spacing, so the extra half bin added 256 Hz at DC.

### Checks at 325 MHz

- In the rebuilt app, **TX frequency** and **Estimated peak** both showed 325.000000 MHz with Auto and with zero I/Q shift. Auto planned 325.100000 MHz at the oscillator and −100 kHz in I/Q. Entering `325.0000001` retained the requested 0.1 Hz increment. The 1.5 GHz +100 kHz preset displayed 1500.1 MHz explicitly.
- With the real Pluto, the following preflight reported `lo_hz=325100000.0`, `rate_hz=2097152.0`, `tx_readback_tone_hz=325000000.0` and `tx_burst=false`. The CLI with `--frequency 325000000` and no offset also reported 325,000,000 Hz. These figures reflect configuration and digital synthesis. The RF comparison below used a separate channel.

```sh
.build/release/ChromaSDRDuplexProbe --preflight --antenna --monitor-rx \
  --frequency 325100000 --tone-offset -100000 --rate 2097152 --bandwidth 1000000 \
  --waveform tone --attenuation -89.75 --duration 0.1 --peak -20
```

- On the live RTL-SDR at 325 MHz, changing **LO trim** from zero to −1.89 ppm kept the dial fixed. Diagnostics showed 324,999,386 Hz, then 325,000,000 Hz after **Reset trim**. A 325.25 MHz off-center view included both candidate frequencies. Original zero trim, AGC and the 100 MHz dial were restored.
- Native RTL samples with the transmitter idle used codes 127 and 128 on both components at 325, 325.25, 433.82 and 434.07 MHz. At 107.5 MHz they used 38 I and 39 Q levels. Each check used 2,097,152 fresh samples after warmup. This confirms the app’s input range warning. The readings do not establish absolute sensitivity.

### Independent RTL comparison

The original probe and the revised app sent 200 ms carriers with the same 433.820 MHz entry, 2,097,152 S/s, 1 MHz bandwidth, antenna path, 0 dB pad, −30 dB TX gain and −20 dBFS peak. An independent RTL-SDR at 434.070 MHz used 2.048 MS/s and fixed 43.9 dB gain. The RTL utility reported that its bandwidth setting failed. Center, gain and sample rate were held constant. A 65,536-point Hann FFT measured the two windows at 31.25 Hz spacing. Each reported estimate uses the mean spectrum of four consecutive 32 ms frames that exceeded both off baselines by at least 15 dB. The comparison used three adjacent bins, the first and last 1.5 s as controls and interpolation for an isolated peak.

| Test | Pluto LO readback | I/Q shift | RTL estimate | Rise over controls |
| --- | ---: | ---: | ---: | ---: |
| Old LO plus offset | 433.819998 MHz | +100.000 kHz | 433.919181 MHz | 18.8–19.1 dB |
| App, Auto | 433.719998 MHz | +100.002 kHz | 433.819190 MHz | 24.9–25.7 dB |
| App, manual negative shift | 433.920000 MHz | −100.000 kHz | 433.819181 MHz | 23.0–25.6 dB |

The negative shift exercised the same mixing direction as Auto at 325 MHz. Both revised bursts moved the sustained signal into the intended window. The old window had no sustained match. Isolated short peaks near oscillator frequencies occurred during setup. Neither the idle control nor earlier −89.75 and −50 dB reference bursts gave a sustained external detection above threshold. No samples clipped.

The relative difference of approximately −810 to −819 Hz (−1.87 to −1.89 ppm) persisted across the comparisons. Two unreferenced radios cannot assign that error to either clock or establish 0.1 Hz absolute accuracy. No calibration was saved from this comparison. Pluto’s own monitor estimated 433.820003 and 433.820000 MHz. Both GUI bursts reported **TX off verified**. Independent libiio checks found −89.75 dB gain and four disabled DDS channels after the reference and revised tests.

### Regression checks for frequency accuracy

`swift build -c release` followed by `CHROMASDR_UI_SMOKE=1 .build/release/ChromaSDRTests` with Hamlib configured passed **970/970**. The suite checks actual generated 12-bit I/Q phase at both tuning limits and fractional targets, the reported LO and sample-rate correction, FFT coordinates, UI controls and cleanup on errors. After `swift build`, focused debug checks passed for duplex (55), TX signal (25), transmitter (9), spectrum (44), LO trim (3) and receiver UI (6). `scripts/build-app.sh` and `codesign --verify --deep --strict dist/ChromaSDR.app` passed. Local measurement logs and power spectra are under `dist/validation/frequency-1828d7b/`.

## Continuous Pluto transmission and window layout · 2026-12-18

### Header alignment

In the packaged 1,280 × 820 pt window at 2× scale, the old title-bar edge ended at x = 460 pixels while the content divider was at x = 464. The two 40 pt rows already had the same height. A full-height native split now spans both regions. At 264 pt sidebar width the divider stayed at x = 528 from top to bottom in Receiver. At 248 pt it stayed at x = 496 in Transmitter. The bottom edge of both header rows was at y = 184. Clicking Hide Sidebar and restoring it with ⌃⌘S retained the 248 pt split, RTTY selection and preview. The offscreen regression exercises both widths, dark appearance, the minimum window size, both dual layouts and restoring the sidebar.

### Real Pluto and RTL-SDR

The tests used an AD9363A Pluto with libiio 1.0 and a USB RTL-SDR. TX checks used the antenna profile, 0 dB external attenuation, −89.75 dB TX gain and a 2,440 MHz LO. Unless stated otherwise, the source was zero I/Q at 2,097,152 complex S/s. They exercise the data path and shutdown. They do not measure emissions, prove an uninterrupted RF waveform, or verify an external receiver’s demodulation.

- The preflight and 100 ms burst succeeded. The first streaming run failed on Stop with a stream stop error (−9) and two interrupted block dequeues (−4). An independent query still showed maximum attenuation and all four DDS outputs disabled. The app reported the cleanup failure.
- The revised transport stops requesting samples, drains queued writes in order and cancels blocked I/O on a 150 ms deadline. EOF and Stop converge on a single cleanup. With the revised debug binary, the live test queued 6,324,224 complex samples in 2.963 s, then stopped in 43 ms. The libiio readback at 14:10:50 UTC matched the expected LO, gain, port A and four zero DDS values.
- Using the packaged app’s **Dual Columns** layout, pane 1 received 107.5 MHz on the RTL-SDR while pane 2 streamed to Pluto and displayed its RX spectrum. **Stop / TX Off** left pane 1 receiving and showed **TX off verified** after 8,781,824 submitted samples. An independent query at 14:10:21 UTC confirmed the LO, −89.75 dB gain, port A and four zeros after quitting. The USB average counts submitted samples, including transfers queued ahead of the radio clock.
- Replaying a four-second raw C16 file of zero samples with **Loop** off completed at exactly 8,388,608 complex samples. The app reported **TX off verified** without pressing Stop. The readback at 14:13:53 UTC again confirmed −89.75 dB gain and four disabled DDS outputs. Switching back restored the original RTL-SDR receiver.
- With **Carrier** and a +100 kHz offset at −20 dBFS, the GUI reported 6,881,280 submitted samples over 3.2 s. Pluto’s RX monitor saw a peak at 2,440.098816 MHz. Its maximum rose from −92.1 dBFS (5 frames) to −63.2 dBFS (418 frames), a difference of 28.9 dB. This includes internal coupling and unequal observation periods. **Stop / TX Off** succeeded and the independent check at 14:20:48 UTC confirmed the LO, gain, port A and all four DDS values.
- A monitored preflight at 3,072,000 S/s failed because the hardware read 3,071,999 S/s. The rate comparison now tolerates 1 Hz of hardware rounding and the LO check allows 2 Hz. The retest passed and the live fixture saw 3,071,999 S/s on both paths. In debug, it took 5.90 seconds to queue 9,273,344 samples, too slow for real-time operation. In release, 9,240,576 samples queued in 2.968 seconds and Stop completed in 35 ms. At 2,097,152 S/s the release build queued 6,291,456 samples in 2.932 seconds and stopped in 50 ms. Separate checks at 14:23:57 and 14:24:01 UTC returned −89.75 dB and all four DDS outputs at zero.
- A sustained run with the release driver measured both directions after queue priming. In 60.032 seconds Pluto accepted 125,861,888 complex TX samples and delivered 125,337,600 RX samples, with no indexed gaps or reported queue drops. Stop took 53 ms. At the 3.072 MS/s setting a second run lasted 8.026 seconds, averaging 3.054 MS/s TX and 3.015 MS/s RX with no reported losses. The independent readbacks at 14:30:08 and 14:30:23 UTC confirmed −89.75 dB and all four DDS outputs disabled. The final package repeated the 3.072 MS/s run for 8.020 seconds, with 24,707,072 TX samples, 24,641,536 RX samples, zero reported RX gaps or drops, a 37 ms stop and matching shutdown readback at 14:33:14 UTC.
- In the packaged app at 3.072 MS/s, the TX pane displayed 3,071,999 S/s and 14,090,240 submitted samples after 4.6 seconds. Clicking **Receiver** stopped TX and restored the RTL-SDR at 100 MHz. Right and Left moved the dial to 100.0125 MHz and back. A separate run at 2.097152 MS/s used ⌘Q during TX after 5,013,504 samples. The process exited. Independent checks after both interruptions at 14:25:55 and 14:26:26 UTC confirmed −89.75 dB and four disabled DDS outputs.
- Both builds passed all three live control checks. In a debug WFM run during compilation, the Pluto queue dropped 16,384 samples. The release build completed 30.002 s and then 60.005 s of concurrent WFM at 107.5 MHz and 2,400 MHz with no indexed gaps or drops. The longer run overlapped compilation and another test process. Neither device reported RDS groups.

### Signal and control checks

In the app with TX off, switching WFM from a generated tone to a 48 kHz mono WAV changed the spectrum. At a nominal 325.100 MHz center with 1 kHz audio, the USB and LSB previews peaked at 325.101120 and 325.099072 MHz respectively. The CW preview now samples a steady mark. An early file chooser allowed duplicate dialogs. The revised picker opens one sheet on the originating window. A single click on **Choose Image** worked from the backgrounded app, and selecting a PNG enabled Robot 36 preview with a single 36.91 s frame. Enabling RDS at the 325 MHz lower edge disabled the send button until the signal fit the hardware range.

The **Binary data** panel previewed FSK, OOK and AFSK over FM. Entering `1AG` as hexadecimal disabled Preview and Start and displayed the expected byte format. Entering `A5 0F` restored the controls. The signal tests recovered FSK bits from phase changes, UTF-8 from 50 OOK repetitions and both AFSK tones after FM demodulation. **AX.25 packet** required a source callsign and produced a one-shot preview for `N0CALL-7`. A separate 192 kS/s FM I/Q test sent two frames through the app’s demodulator and packet decoder. Both decoded with correct addresses, text and frame checksums. No packets or received recordings were sent over the air.

Synthetic tests passed WFM demodulation and RDS decoding at 2,097,152 S/s, including PI, station name and RadioText. A 6.5 s check recovered 73 groups, an eight-character service name and 64 characters of RadioText with no detected CRC or offset errors. An image round trip through FM I/Q at 96 kS/s recovered all 240 Robot 36 lines in the native receiver. Microphone tests used generated PCM and a test capture session, including release and loss of window focus. No live microphone was opened.

The preview labels the strongest FFT bin. At 2,097,152 S/s and 4,096 points each bin spans 512 Hz. Its displayed center can differ from the precise source frequency.

The quantizer and Pluto validator now measure the joint I/Q magnitude. A full-scale diagonal at −20 dBFS produces (144, 144) instead of (204, 204). The latter exceeded the setting by about 3 dB. Tests cover over-range complex input, phase preservation and rounding at the digital peak limit.

### Transmitter verification

| Command or check | Result |
| --- | --- |
| `swift build` and `swift build -c release` | Passed |
| `CHROMASDR_HAMLIB_RIGCTL=/tmp/ChromaSDR-full-4101420/hamlib-4.7.2/tests/rigctl CHROMASDR_UI_SMOKE=1 .build/release/ChromaSDRTests` | 959/959 with Hamlib 4.7.2 and offscreen UI |
| `CHROMASDR_UI_SMOKE=1 .build/debug/ChromaSDRTests` | 948/948 before the final rate, peak and data modes |
| `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='TX signal' .build/debug/ChromaSDRTests` | 25/25 |
| Same debug command with `duplex` and `workspace UI` filters | 47/47 and 1/1 |
| `CHROMASDR_CONTROL_HARDWARE=both CHROMASDR_TEST_FILTER='control API hardware' .build/release/ChromaSDRTests` | 3/3 |
| `scripts/build-app.sh` and `codesign --verify --deep --strict --verbose=2 dist/ChromaSDR.app` | Built, ad hoc signature valid, binary checksum matched after UI checks |

### Reproducing the live stream check

To reproduce both rates, connect one Pluto matching the antenna setup above and run these commands from the repository root. The duration setting accepts 1–120 seconds. For runs of five seconds or more, both RX and TX must sustain at least 95% of the requested rate. The hardware test is excluded from ordinary test runs.

```sh
CHROMASDR_PLUTO_STREAM_HARDWARE=1 CHROMASDR_PLUTO_STREAM_SECONDS=60 \
  CHROMASDR_TEST_FILTER='pluto live' .build/release/ChromaSDRTests
CHROMASDR_PLUTO_STREAM_HARDWARE=1 CHROMASDR_PLUTO_STREAM_SECONDS=8 CHROMASDR_PLUTO_STREAM_RATE_HZ=3072000 \
  CHROMASDR_TEST_FILTER='pluto live' .build/release/ChromaSDRTests
```

## Workspace, tuning and live signal tools · 2026-12-18

The starting build at `ba6fc5b` opened a second pane when switching an active RTL-SDR to Transmitter with a free Pluto. Its Workspace heading was 52 points below the extra status row. In live FM the same frequency appeared in the pane list, active session, header, dial and footer. The earlier [analysis and processing work](#receiver-dsp-and-analysis-expansion--2026-12-15) was reachable by scrolling down and expanding separate disclosures.

### Live controls

These checks used the packaged app on macOS with an RTL-SDR and PlutoSDR. In a 1,280 × 820 pt window the Workspace heading and both mode selectors now share a center line 72 pt from the top. The footer showed the active VFO and mode, input sample rate, RF gain mode, FFT size, squelch, live noise floor and speaker status. Stopping removed the live reading. The Pluto rate read 2.097152 MS/s. Opening Processing on the left and Analysis on the right kept both receiver rows aligned and both scroll positions at zero.

On the RTL-SDR at 107.5 MHz, the four buttons moved the dial through 107.625, 107.6375, 107.625 and 107.5 MHz. Switching to Transmitter showed the available Pluto and **TX off** in the same single pane. Switching back restored RTL-SDR, 107.5 MHz and the selected filters. The radio was stopped and ready for Start. With two panes added explicitly, switching Pluto to Transmitter kept the RTL-SDR receiving. Trying to select the occupied Pluto from the other pane identified the pane using it. These checks exercised mode changes with TX off.

**Analysis** showed live normalized entropy, flatness, crest, occupied bandwidth, noise floor and occupancy. Saving a reference changed the spectrum overlay and interference comparison, and clearing it removed both. On the RTL-SDR, **Processing** exposed a 300 Hz high-pass cutoff and 12 dB noise reduction after enabling each control. A 2.58 s system audio capture confirmed noisy FM output with both enabled. This was a control and audio-path check. On Pluto at 325.275 MHz, the Analysis noise floor and footer both read −91.6 dBFS on the same update.

### Keyboard tuning

With the RTL-SDR active, Right and Up moved 100 MHz to 100.0125 and 100.025 MHz. Shift-Down moved to 99.9 MHz. Left and Down moved to 99.8875 and 99.875 MHz. Left and Right inside the ⌘F editor preserved tuning. After clicking on the plot, Shift-Right advanced 100.116664 to 100.241664 MHz. On Pluto, Right moved 325 to 325.025 MHz and Shift-Up reached 325.275 MHz. Selecting the RTL-SDR and pressing Left changed just that radio. Pressing Up in the Pluto Transmitter pane left the RTL-SDR alone. Returning to Receiver restored Pluto at 325.275 MHz and Down moved it to 325.25 MHz.

Two additional checks caught a fixed step reverting to Auto on a mode change and a stale layout label after closing one pane. On the final build, choosing 100 kHz and pressing Up and Shift-Right changed 100 MHz to 100.1 MHz and then 101.1 MHz. A Transmitter round trip retained 101.1 MHz and the 100 kHz step. Left reached 101 MHz. **Dual Rows** added a Pluto pane with an independent 25 kHz step. Closing it while receiving switched the layout to **Single**. **Add Pane** restored **Dual Rows**. Up in the keyboard shortcuts sheet left the frequency unchanged.

The first narrow layout check found that showing a scrollbar at 319 pt moved the dial by 7 pt. The updated test checks the positions of the dial, step menu, chevron and both tool buttons before and after opening each tool. Separate checks cover high-pass slider precision, saving and clearing a trace, keyboard focus, simultaneous reception, recordings across role changes and stopping during transmitter startup.

### Workspace verification

Both `swift build` and `swift build -c release` succeeded. The UI suites ran with `CHROMASDR_UI_SMOKE=1`. The release run also set `CHROMASDR_HAMLIB_RIGCTL` to the Hamlib 4.7.2 client.

| Check | Result |
|---|---|
| `.build/debug/ChromaSDRTests` | 913/913 passed |
| `.build/release/ChromaSDRTests` | 914/914 passed, including the external Hamlib client |
| `CHROMASDR_CONTROL_HARDWARE=both CHROMASDR_TEST_FILTER='control API hardware' .build/release/ChromaSDRTests` | 3/3 passed |
| `CHROMASDR_TEST_FILTER='radio soak hardware' CHROMASDR_SOAK_SECONDS=30 CHROMASDR_SOAK_MODE=wfm CHROMASDR_SOAK_RTL_HZ=107500000 .build/release/ChromaSDRTests` | 30.0015 s overlap, zero indexed gaps or drops, both stopped |
| `scripts/build-app.sh`, `codesign --verify --deep --strict dist/ChromaSDR.app`, `plutil -lint dist/ChromaSDR.app/Contents/Info.plist` | Passed |

The simultaneous run processed 61,374,464 RTL-SDR samples at 107.5 MHz and 63,029,248 Pluto samples at 2,400 MHz. Neither stream produced stereo lock or RDS groups.

## Receiver and Transmitter panes · 2026-12-18

These checks used the packaged app and native macOS controls after `3da8431`. Audio came from the macOS speaker stream. The connected RTL-SDR and PlutoSDR were the only local choices. The first pane selected RTL-SDR on its own. A remote radio could be connected, stopped, restarted and disconnected. The free RTL-SDR returned to the first pane while Pluto stayed selected in the second. Developer signal generators live in a separate SwiftPM target. The packaging script checks the app binary for linked fixture symbols.

### Single-click transmission

Selecting **Transmitter** while the RTL-SDR was receiving WFM opened a second pane for Pluto. On the final direct-send path, the antenna profile used 0 dB external attenuation, zero I/Q, −89.75 dB TX gain, a −20 dBFS peak limit, 2,097,152 S/s and 2,440 MHz for both LOs. One press of **Transmit Burst** sent 209,715 samples (100 ms). The pane reported **TX off verified** and `burstComplete`. The RTL-SDR stayed at 97.4 MHz with continuous noisy audio in a 3.88 s system capture. Returning Pluto to Receiver restored 325 MHz in the stopped state.

After shutdown at 12:52:20 UTC, an independent libiio connection read 2,440,000,000 Hz, port A, −89.750000 dB gain and zero on every DDS output (altvoltage0–3). This checks the send operation and shutdown settings. Zero I/Q can produce leakage. No external RF level was measured. The earlier staged interface also completed a zero-I/Q burst with identical settings after a successful cancellation check.

### Weak FM listening

At the original RTL-SDR setting of 97.4 MHz, automatic gain and 2.048 MS/s, static obscured almost all programming. **Weak FM** reduced the harsh upper frequencies. No clear words could be established at 97.4. At 107.5 MHz, voices were easier to hear in the filtered sample.

After a [tuner sweep](wfm-stereo-rds-design.md), the second comparison used a 97.15 MHz center, 97.4 MHz VFO, 1.024 MS/s, 49.6 dB gain confirmed on the radio, −85 dBFS squelch and unchanged 0.7 speaker level. The app's 19 kHz peak read +7.6 and +5.7 dB on separate updates. Peaks of this size can also occur in noise. No stereo lock or RDS group was established.

| macOS speaker stream | Duration | Sampled RMS | 6–10.5 kHz relative to 0.3–3.2 kHz |
|---|---:|---:|---:|
| WFM | 3.28 s | −13.7 dBFS | −10.2 dB |
| Weak FM | 5.46 s | −21.8 dBFS | −43.2 dB |

The measurement used 256-sample Hann windows at 24 kHz, every fourth window after the first 200 ms. It compares different moments of a changing signal and describes the output spectrum. For speech recovery with a known reference, see the [controlled comparisons](wfm-stereo-rds-design.md).

### Integrated test results

`swift build -c release` followed by `scripts/test-matrix.sh --bin-dir .build/release --hardware 30` passed 932 distinct Swift cases and all auxiliary checks using the cached [recorded signal fixtures](testing.md#full-test-matrix) and Hamlib 4.7.2. This includes 906 default, offscreen and Hamlib cases. The two-hour accelerated RDS replay produced 81,720 complete groups. Both receiver probes, all three physical control cases and two recording cycles per radio passed. The live WFM overlap was 30.006 s with no reported gaps or drops. There was no stereo lock or local RDS group.

The first run caught the opt-in hardware control tests using the developer fixture repository. They now inject the same hardware manager as the app. The rigctl in-flight timeout case also occasionally expired before its handler started. The test now controls timer delivery, with separate real-time idle coverage. A delayed device-open test exercises Quit before a burst can start. The independent `ChromaSDRDuplexProbe --preflight --antenna --frequency 2440000000 --attenuation -89.75 --waveform silence --duration 0.1` reported `tx_burst=false` and completed shutdown.

### Scripted retunes

A subsequent concurrent debug recording check exposed stale I/Q between a tune command and its next scripted capture. A timed recording now waits for the requested center and sample rate within its existing timeout. The first matching block establishes the sample sequence. Later frequency or rate mismatches, index gaps and restart flags interrupt capture. The regression checks validate exact length and clean metadata, including 512,000 samples per 500 ms at 1.024 MS/s. Twelve concurrent workspace repetitions across three workers passed.

After the fix, `.build/debug/ChromaSDRTests` passed 895/895 cases. With `CHROMASDR_HAMLIB_RIGCTL` pointing to Hamlib 4.7.2 and `CHROMASDR_UI_SMOKE=1`, `swift run -c release ChromaSDRTests` passed 906/906. The bundle from `scripts/build-app.sh` passed `codesign --verify --deep --strict dist/ChromaSDR.app`. Its executable contained no simulator or transmit permit symbols.

In that bundle, the Python console ran two successive tune and capture pairs on the live RTL-SDR at 2.048 MS/s. Each tune requested an immediate 0.5 s recording, first at 97.4 MHz, then at 107.5 MHz. The console reported all four commands in order and displayed **Completed**. Both I/Q and JSON pairs were created. The receiver showed 107.5 MHz before **Stop** and quit cleanly.

### SSTV through the receiver

On the live Pluto, **Mode → SSTV** reached Robot 36 sync search while the RTL-SDR kept playing. **Return to FM** kept reception running. For the image check, a local [rtl_tcp source](sstv-validation.md) supplied known FM color bars at 145.8 MHz and 1.024 MS/s. The first build lost synchronization on **Add Pane** at line 9. With decoding separated from display updates, adding the second pane at line 6, changing its role and editing its settings allowed the frame to reach line 240 with zero resets. The red, green, blue and white image and **Save PNG** were visible. This was a controlled signal through the live receiver path. Local off-air SSTV remains unverified.

## Live app checks after 3ad2035 · 2026-12-18

### Listening and tuning

These checks used the app’s controls and captured macOS system output. They assess what reached the speaker stream. Acoustic volume and RF power were not measured.

| Task on `3ad2035` | Observation |
|---|---|
| Listen to RTL-SDR WFM at 107.5 MHz | Noisy but intelligible Cantonese speech before and after applying a 300 Hz high-pass, 3,490 Hz low-pass and 12 dB noise reduction. The app showed no pilot lock or RDS groups. |
| Switch channels at a 107.28 MHz receiver center | VFO 1 at center produced noise. VFO 2 at +220 kHz recovered speech at 107.5 MHz. A bookmark saved that station. |
| Edit the dial and reopen the bookmark | Tab left the dial showing 107.25 MHz while the tuned channel remained at 107.5 MHz. Selecting the 107.5 MHz WFM bookmark showed a blank name and the editor’s 100 MHz FM defaults. |
| Add Pluto while listening to RTL-SDR | Speech cut off mid-sentence when focus moved to the silent new pane. With both radios receiving, Pluto at 2,400 MHz produced open-squelch FM noise. USB sounded much quieter. |
| Compare a saved reference in **Sensing** | Stepping the center up 100 kHz showed a grid mismatch. Stepping back restored comparison. |
| Scan with the plot at 2× zoom | The visible range was 106.988–108.012 MHz. **Scan Band** covered 106.476–108.524 MHz and found three peaks near 107.5 MHz. Selecting the strongest, 107.5005 MHz, tuned the receiver but left it stopped despite **Audio** being on. Speech returned after **Start**. |

On the first rebuilt app, **⌘F** → `107.25` → Tab restored the 107.5 MHz dial. The saved WFM row populated its name, mode, sample rate and squelch. Editing the draft to 107.525 MHz and choosing **Apply to Active Pane** tuned 107.525 MHz while the saved entry stayed at 107.5 MHz.

RTL-SDR speech continued through **Add Pane** and tuning Pluto. The original 7.7 s capture ended with 3 s of silence. On retest all 15 complete half-second windows of the 7.76 s capture contained audio. With Pluto selected, the status bar identified **Pane 1 · Audio on**. Moving **Audio** from RTL-SDR to Pluto FM and back produced speech, loud receiver noise, then speech again. The single speaker indicator followed both transfers.

On the integrated release, the **Scan Band** help explained the full receiver span at 2× zoom. RTL-SDR found five hits. Clicking 107.502500 MHz left the pane stopped and silent. With **Audio** off, **Listen** at 107.500500 MHz started WFM. The system output capture contained 3.5 s of silence followed by intelligible speech. **Stop** showed **Audio starts with receiver**.

With linked tuning enabled, Pluto showed a warning at 107.513 MHz. Entering 1,500.1 MHz tuned both radios and cleared the warning without manual dismissal.

On the integrated release, RTL-SDR VFO 1 switched from FM to AM at 107.5 MHz. VFO 2 at 107.6 MHz used a 100.0 Hz CTCSS gate. Once settled, the closed gate kept the speaker stream silent for 2.16 s. Returning VFO 1 to FM restored audio with **Off · detect only** and **Squelch open**. This verified independent NFM settings. No positive CTCSS decode was established.

The temporary 107.5 MHz WFM bookmark survived relaunch intact. Removing it restored the empty library.

### Duplex confirmation and return

On `3ad2035`, validating the 1.5 GHz tone preset on Pluto interrupted 2.4 GHz reception. Escape canceled the final confirmation without sending a burst, but the panel stayed **Armed** until permit expiry. The app verified TX off and left reception stopped at 1.5 GHz. An independent libiio read at 10:14:42 UTC showed −89.75 dB TX gain, port A and zero on all four DDS outputs.

On the rebuilt app, setting 30.72 MS/s and 250 ms disabled **Validate** and showed a 34.133 ms maximum. At the preset rate, Escape from the final confirmation immediately showed **Stopped**, reported the canceled burst, verified TX off and restored the stopped 2,400 MHz receiver.

After fresh validation and arming, the operator confirmed one **Authorized Lab OTA** tone at 1,500.1 MHz. The burst used 524,288 complex samples at 2.097152 MS/s for 250 ms, −20 dBFS, −30 dB TX gain and a declared 0 dB pad. Hardware readback matched FDD and port A.

| Observation | Result |
|---|---|
| Pluto RX monitor | Peak at 1,500.100864 MHz. From −84.3 dBFS over 1,343 frames before TX to −24.0 dBFS over 37 frames during the request, a 60.3 dB rise. Internal coupling is possible. |
| RTL-SDR speaker monitor | DSB, LO 1,499.7 MHz, VFO 1,500.0985 MHz and 32.8 dB gain readback. The 11.7 s macOS output capture had no clear 1.5 kHz beat. Left-channel RMS was about −82 to −79 dBFS in 250 ms windows. Independent reception remains inconclusive. |
| Shutdown and return | The app reported `burstComplete` and verified TX off. **Done** restored 2,400 MHz FM, stopped. At 10:21:46–47 UTC an independent libiio read showed −89.75 dB TX gain, port A and all four DDS raw values at zero. |

### Regression checks

The default release suite passed 891/891 before the changes and 901/901 after integration. With all nine offscreen UI checks enabled, debug and release each passed 910/910. The local build and test logs are in `dist/validation/real-use-3ad2035/`. The following focused filters cover the fixes. Counts overlap.

| Filter | Result |
|---|---|
| `receiver UI` with `CHROMASDR_UI_SMOKE=1`, debug | 4/4. Tab and Shift-Tab restored the tuned center. Return and the apply button retuned. A simulator scan result tuned silently, disabled **Listen** in raw mode and started monitoring with **Listen** in FM. |
| `frequency manager`, release | 13/13. Row changes retained separate drafts. Apply tuned an edit without storing it and rejected malformed input. FM settings survived VFO and mode switches. |
| `audio output`, release | 45/45, including three pane cases for startup routing, focus changes, explicit speaker transfer and mute. |
| `workspace linked tuning`, release | 1/1. A skipped 107.2925 MHz tune cleared its warning after recovery at 1,500.1 MHz or unlinking. An unrelated device error remained visible. |
| `duplex lab`, debug | 18/18, including cancellation and receiver restoration. The broader `duplex` and `pluto` filters passed 51/51 and 39/39. |

## Integrated tests after 4101420 · 2026-12-18

The [test matrix](testing.md#full-test-matrix) runs the package, offscreen UI, recorded signals, file interchange, OTA detector and recording stress checks. Use `scripts/test-matrix.sh --hardware 30` to add the parallel probe, control tests, simultaneous WFM and two recording cycles on both radios. [Pluto transmission](#pluto-tone-with-an-offset-rtl-sdr-monitor) was a separate, manually confirmed app test. The local evidence directory is `dist/validation/full-4101420/`.

### Software and packaging

The integrated build passed **891/891** default cases in debug plus eight offscreen UI cases. The release run passed **926 distinct Swift cases** and every auxiliary stage. The debug and release builds used identical SHA-256 manifests for all 191 Swift source files. All six executable hashes in `integrated-release/matrix.lH9rlK5y/binaries.sha256` matched. To reproduce this run, supply [the fixtures and Hamlib client](testing.md#full-test-matrix) and run `scripts/test-matrix.sh --bin-dir .build/release --hardware 60`.

| Release cases | Passed |
|---|---:|
| Default suite, offscreen UI and external Hamlib client | 891 + 8 + 1 |
| RDS, WA8LMF, NO-84, Robot 36, radar and interchange | 3 + 7 + 1 + 3 + 3 + 5 |
| Physical controls and simultaneous WFM | 3 + 1 |

The four audio probes, independent Python readbacks, offline OTA check, parallel hardware probe and simulator and hardware recording stress tests are separate from the Swift total. The matrix found no duplicate case names.

The debug `duplex` filter passed 48/48. It includes the Duplex Lab UI case. Its other cases also run in the default suite.

The initial release runner at `4101420` passed 899 distinct Swift cases across 871 default, eight offscreen UI and 20 recorded signal and interchange cases. The accelerated [RDS replay](wfm-stereo-rds-design.md#accelerated-replay-with-a-tuning-offset) recovered 81,720 groups with one block error at each of 359 joins. The offline OTA checks, independent file readers and two-session simulator recording checks also passed.

An intermediate build before the RTL cancellation, remote retry and direct POCSAG changes passed **914 distinct Swift cases** in the expanded matrix. The 883 default, eight offscreen, one Hamlib and 22 recorded or interchange cases all passed. All auxiliary stages passed and the SHA-256 of the existing `dist/audio-probe.wav` was unchanged. Separate negative controls rejected empty or incomplete reports, UI-only output, missing independent readbacks, wrong probe modes and failed commands.

The audio probe rendered 48,000 frames each of mono and stereo tone and 24,000 frames of synthetic stereo WFM, with pilot lock and zero dropped frames. The UDP loopback received 24/24 mono and 47/47 stereo packets. Both streams passed S16LE byte order, layout and packet size checks. The four probes ran without speaker playback.

In an isolated clean clone of `4101420` with a local `v0.1.0` tag, `scripts/release.sh --version 0.1.0` produced a macOS ZIP and corresponding source tarball. Both SHA-256 checks passed. The extracted app passed code signature verification. On the simulator, switching from the second VFO at 100.220 MHz USB to the first in FM finalized a mono 48 kHz WAV with 243,888 frames (5.081 s). The sidecar kept the 100 MHz receiver center and the USB slice tuning. Muted playback, pause and seek worked. This local rehearsal excluded publishing, hosted CI and clean-machine installation.

### Python and Hamlib in the app

On the simulator at 100.1 MHz and 1.024 MS/s, **Timed I/Q Capture** initially wrote 372,736 samples (364 ms) for a 500 ms request. Running the example again reused an occupied filename. The revised [capture command](receiver-workspace.md#record) counts contiguous samples, trims the last block and uses a new filename by default.

In the rebuilt app, four runs of the example each saved exactly 0.500 s. All four file sizes and SHA-256 digests matched their sidecars with zero indexed gaps or drops.

| Receiver | Center | Rate | Captures | Complex samples per file |
|---|---:|---:|---:|---:|
| Simulator | 100.1 MHz | 1.024 MS/s | 2 | 512,000 |
| RTL-SDR | 100.1 MHz | 1.024 MS/s | 1 | 512,000 |
| Pluto | 325 MHz | 2.097152 MS/s | 1 | 1,048,576 |

The earlier server accepted plain TCP control but Hamlib 4.7.2 reported malformed capability replies and a protocol error, despite a zero process exit code. The [rigctld integration](receiver-workspace.md#hamlib-control) now reports the current receiver span and available slices. The focused suite passed 20/20, including a real `rigctl -m 2` client checking returned values on fresh connections across nine modes.

With two simulator slices and the server enabled from **Network**, `rigctl -m 2 -r 127.0.0.1:4532 f m v` read VFO A at 100.1 MHz in FM. Sending `V VFOB F 100175000 M AM 0 L SQL 0.5` moved VFO B to 100.175 MHz AM and −55 dBFS squelch. Both the GUI and a new client connection confirmed the changes. The receiver center stayed at 100.1 MHz. Disabling the listener closed the port.

### Recorded packets in the app

Two loopback rtl_tcp feeds exercised the running app in FM at 2.048 MS/s with **Decoders → AX.25 / APRS** enabled. A remodulated excerpt of WA8LMF track 3 at 144.39 MHz yielded a Mic-E position, 67° course and 310 m altitude. Diagnostics showed 72,466,432 processed samples and zero queue loss. The packet display now escapes control characters.

An eight-second excerpt of the [SDRangel NO-84 satellite recording](ax25-validation.md) resampled from 24 kS/s at 145.825 MHz yielded two position reports and one telemetry packet. The app showed 31,834,112 processed samples, 99.9% of nominal over 2.06 s and zero queue loss. Disabling the decoder cleared the entries. This check exercised recorded RF through the receiver and decoder. Reception of local AX.25 traffic remains unverified.

Using **⌘O** on the full WAV without a sidecar opened the I/Q player at 145.825 MHz, 24 kS/s and 50.99 s. Choosing **AX.25** rewound and paused the player. With audio off, playback started at 1× and finished at 4× with **eight verified packets**. These included messages, Mic-E and telemetry sequence 23 with analog readings 810, 341, 667, 710 and 385 and digital bits `00011000`. Control characters appeared as escapes. Rewinding cleared the count.

The `scripts/ax25-iq.sh` case checks all 1,223,784 native complex samples through both playback and the FM receiver registry. Eight packet hashes matched independent Dire Wolf results. A separate WA8LMF test recovered a Mic-E report and DTMF on one VFO. The [loopback server](../scripts/rds-gui-replay.py) passed header, signal and blank retune checks with Cambridge, NO-84 and WA8LMF recordings.

Two [remote connection](hardware-setup.md#remote-rtl_tcp-and-spyserver) tests verified recovery after a refused rtl_tcp connection and a dropped SpyServer stream. In the app, a refused connection left the settings editable and **Retry** available. After **Clear Errors**, the sheet showed **Not connected**. Escape and reopening restored the host, port and 96 MHz center. Changing the port to the BBC Camb replay server and pressing Return restored reception. WFM showed stereo lock and `BBC Camb`. Diagnostics showed 36,618,240 processed samples, 100.0% of nominal and zero queue loss.

In a separate forced server dropout, the pane reported **Receiver disconnected**. Diagnostics identified the retained counters as **Last received measurements**, showing 27,164,672 processed samples and zero queue loss.

### Synthetic paging

The `POCSAG` filter passed 39/39 cases in debug and release. [Synthetic direct 2-FSK I/Q](pocsag-validation.md) traversed FM demodulation and the selected VFO registry at 512, 1,200 and 2,400 baud, with both polarities, ±1.5% baud drift and a +230 Hz carrier offset. The messages included a tone-only call, digits and text spanning two batches. The independent multimon-ng decoder recovered all three generated calls at each rate with error correction off. Off-air paging remains unverified.

In the app, **Decoders → POCSAG** recovered the tone-only call, `12345` and `CHROMA SDR` at 1,200 baud from the rtl_tcp replay. Selecting 2,400 baud cleared the message list and yielded no spurious calls. Returning to 1,200 baud restored decoding. Diagnostics reported 73,465,856 samples processed at 99.9% of nominal with zero queue loss.

### Concurrent reception and recording

On RTL-SDR and Pluto, the three hardware Control API cases passed. The WFM runs overlapped for **120.001 s** with zero indexed gaps or dropped samples. Both stopped cleanly. Neither reported a pilot, stereo lock or RDS groups (`rf/soak120.log`).

| Radio | Center | Nominal rate | Complex samples | 48 kHz audio frames | Longest interval |
|---|---:|---:|---:|---:|---:|
| RTL-SDR | 107.5 MHz | 2.048 MS/s | 245,825,536 | 5,761,537 | 32.018 ms |
| Pluto | 2.4 GHz | 2.097152 MS/s | 250,052,608 | 5,723,251 | 51.440 ms |

A later 45 s matrix run failed one hardware control case when the RTL-SDR tune from 100 to 101 MHz returned HTTP 422. The other two control cases passed. The matrix continued to the WFM and recording stages. Both radios stopped cleanly after **45.001 s** of overlap with 92,209,152 RTL-SDR and 94,388,224 Pluto samples, no indexed loss, pilot or RDS groups. All four recording checks passed (`final-matrix/matrix.HpQAip6u/`).

Repeating the parallel probe followed by the RTL-SDR control test reproduced the failure in 1/4 release runs and 2/12 debug runs. Diagnostics exposed an asynchronous read status of −5 while draining a canceled transfer. An experimental build that accepted −5 after cancellation initially passed 12 sequences, then crashed in `libusb_submit_transfer` on reconfiguration. Reducing the queue to two buffers produced another −5 and a crash in `darwin_async_io_callback` across 15 attempts.

The [RTL-SDR adapter](hardware-setup.md#rtl-sdr) now serializes reads for librtlsdr 0.9 on macOS, completing each USB read before reconfiguring. Other versions keep queued reads when both asynchronous entry points are available. A negative asynchronous return ends the stream and prevents reusing the failed handle. The `RTL async` tests passed 14/14. The serialized build passed **16/16** parallel probe and RTL-SDR retune sequences, followed by **3/3** live hardware control cases (`rf/controls-repeat/sync-*.log`, `pair-sync.log`).

The integrated release matrix repeated all three control cases and ran simultaneous WFM for **60.002 s** with serialized RTL-SDR reads. RTL-SDR at 107.5 MHz processed 122,912,768 samples. Pluto at 2.4 GHz processed 126,042,112. Both stopped cleanly with zero indexed gaps or drops. Neither reported a pilot, stereo lock or RDS groups. The next two recording cycles verified 16,580,608 samples in four files.

The parallel probe previously exited successfully with empty output. After the fix, `ChromaSDRProbe --parallel --frames 10 --seconds 3` reported ten frames on each device, 327,680 samples on RTL-SDR and 163,840 on Pluto, with no host gaps or drops. The matrix checks both reports explicitly.

The [dual recording stress test](hardware-setup.md#validation-status) verified all four native files in two cycles of two seconds at the default rates. At 3.2 MS/s on RTL-SDR and 3.072 MS/s on Pluto (3,071,999 S/s readback), both builds verified four files across two cycles of five seconds with zero indexed gaps or drops.

| RTL-SDR reads | Overlap per cycle | Complex samples verified | Lowest RTL-SDR rate | Report |
|---|---|---:|---:|---|
| Queued | 4.864 s, 4.984 s | 62,537,728 | 3.182 MS/s | `rf/fast.json` |
| Serialized | 4.860 s, 4.957 s | 62,570,496 | 3.187 MS/s | `rf/fastsync.json` |

With serialized reads, a separate five-second two-slice RTL-SDR run processed 486 buffers per slice at 3.183 MS/s (99.47% of nominal). The VFO bank took 2.12 ms at the 99th percentile (`rf/rtl32-sync.json`). These short runs check delivery through the host queues. [Earlier native timing](#rtl-sdr-usb-read-comparison) showed a small delivery deficit for synchronous reads. A zero queue-loss count cannot exclude loss in the device, driver or USB path.

Separate two-slice FM/WFM runs verified two recordings totaling 135,004,160 samples on RTL-SDR at 3.2 MS/s and one with 12,156,928 samples on Pluto at 3.072 MS/s. At a requested 30.72 MS/s, Pluto delivered **5.91 MS/s** in a three-second single-slice run. The stress test correctly failed its 95% pace requirement despite zero host queue loss (`rf/overload.json`). Six bias-tee software checks passed. This generic RTL-SDR lacks the supported hardware profile for a physical voltage test.

### Pluto tone with an offset RTL-SDR monitor

The RTL-SDR used 1,499.7 MHz, 2.048 MS/s and 32.8 dB fixed gain. The 1,500.1 MHz target was 400 kHz above center. A 12.128 s [quiet preflight](hardware-setup.md#check-a-saved-rtl-sdr-burst) passed with zero repeated FIFO patterns in 3,302 blocks, 1.21 dB target spread, +1.69 dB target excess and +2.31 dB guard excess (`rf/tone-preflight.json`).

At **00:48:08.126 UTC**, a fresh **Authorized Lab OTA** confirmation in [Duplex Lab](duplex-ui.md) sent a 250 ms, 524,288-sample tone at +100 kHz from a 1.5 GHz LO, −20 dBFS peak and −30 dB TX gain. External attenuation was 0 dB. The board used FDD, port A, 2,097,152 S/s and 2,097,152 Hz bandwidth. The app reported `burstComplete` and verified TX-off. At 00:48:52 UTC independent libiio readback showed −89.75 dB TX gain, port A and all four DDS outputs at zero (`rf/post-tone-readback.log`).

Pluto's own RX monitor peaked at 1,500.100864 MHz, rising **59.3 dB** from −83.3 dBFS (1,018 frames) to −24.0 dBFS (37 frames). Internal coupling can contribute. The external RTL-SDR recorded 68,321,280 samples in 33.36 s with a matching SHA-256, zero indexed loss and zero repeating blocks in 9,085. Within ±1 s of confirmation, the strongest four consecutive 16 ms windows rose only **2.75 dB** against the 10 dB threshold. The best result anywhere in the capture, +4.69 dB, began 1.020 s after confirmation (`rf/tone-iq.json`).

Independent native captures at each tested center from 433.7 to 1,630 MHz showed only two distinct I levels, including all three tested gains at 1,499.7 MHz. At 107.5 MHz there were six. A quiet baseline and fresh samples cannot establish receiver sensitivity. The external path remains inconclusive and radiated power is unmeasured.

### RTL sample diagnostics

After two seconds of consistent observations, **Receiver Diagnostics** reports a repeating 1,880-pair pattern or at most two distinct values per I/Q component. A periodic signal can also repeat. The warnings leave reception running. A separate [transport check](#rtl-sdr-sample-repetition) stops confirmed stale streams.

In the packaged app, tuning RTL-SDR from 100 to 101 to 1,499.7 MHz at 2.048 MS/s produced the two-level advisory at 41,615,360 samples and two retune gaps. With Pluto receiving at 325 MHz and 2.097152 MS/s, retuning only RTL-SDR to 107.5 MHz cleared the advisory. RTL-SDR reached 92,569,600 samples and three retune gaps. Pluto reached 17,776,640 samples with no gaps. Both panes showed 100% of nominal and zero lost samples. Both stopped cleanly.

Replaying raw recordings through the diagnostic at 64 ms intervals flagged repetition in all 490 sampled blocks from the earlier stale capture. The quiet preflight and burst above showed low sample diversity in 190/190 and 522/522 blocks respectively, with no repetition (`rf/replay-diagnostics.log`).

Reading the interleaved samples directly reduced the average inspection time for the quiet block from 91.31 µs to 1.41 µs over 20,000 iterations. The earlier repeated block took 1.85 µs after the change. These timings measure the diagnostic alone (`rf/measure-diagnostics.log`, `rf/measure-optimized.log`).

## Receiver and Duplex Lab checks · 2026-12-18

These checks used the signed local macOS app and package test runners during development after `4b88f1c`. The radios were RTL-SDR and Pluto. Logs and captures are local to the test Mac under `dist/validation/lab-4b88f1c/`.

### Software verification

The builds with the pace display and clip trimming passed **871/871** default cases in both debug and release. The SHA-256 manifests matched across all 191 Swift sources. Both runs included six `trigger clip` and three `spectrum receiver pace` cases. The local `suite/` folder holds build, test and replay logs. See [Testing](testing.md) for the commands.

With `CHROMASDR_UI_SMOKE=1`, both builds passed `receiver UI` 3/3, `recording UI` 2/2, `spectrum UI` 1/1 and `control API UI` 1/1. The `duplex` filter passed 48/48 in both builds, including the eighth offscreen case, `duplex lab UI`. The other duplex cases overlap the default suite.

The two opt-in [Cambridge broadcast tests](wfm-stereo-rds-design.md#reproduce-the-broadcast-checks) passed in release. The 96 MHz recording recovered all groups and the traffic flag change. Wideband replay recovered 39 groups for BBC Camb, 38 for Cam FM and 38 for Radio 1. The intervening 97 MHz check produced no groups.

The [peak clip](receiver-workspace.md#record) tests checked a saved 256,000-sample file at 1.024 MS/s and a 56,252-sample window at 225,001 S/s. The 50 ms and 200 ms spans round up independently. The trigger is the start of the first input block with a qualifying spectrum peak, so its timing depends on the block size and spectrum settings. The [pace tests](receiver-workspace.md#inspect) reproduced the Pluto intervals below, checked warning recovery and excluded simulator and remote streams from hardware warnings.

### Dual WFM after RTL-SDR recovery

The first run used a release build with the RTL-SDR repetition check and vectorized FIR, before the pace display and clip trimming changes. Both radios processed WFM and FFTs simultaneously for **90.001065708 s**. Each row covers the receiver’s full run, including staggered startup (`wfm90.log`).

| Radio | Center | Nominal rate | Elapsed | Complex samples | 48 kHz audio frames | Longest interval |
|---|---:|---:|---:|---:|---:|---:|
| RTL-SDR | 107.5 MHz | 2.048 MS/s | 90.721 s | 185,794,560 | 4,354,561 | 43.769 ms |
| Pluto | 2.4 GHz | 2.097152 MS/s | 90.017 s | 188,481,536 | 4,314,001 | 52.304 ms |

The final release runner repeated the WFM check with `CHROMASDR_SOAK_SECONDS=30`. Overlap was **30.007603042 s**. RTL-SDR processed 61,505,536 samples and Pluto processed 63,127,552 (`wfm-final.log`). Both runs passed 1/1 with zero indexed gaps or drops and clean shutdown. Neither radio reported a pilot, stereo lock or a valid RDS group.

Both builds passed 3/3 hardware Control API cases (`control-hardware.log`, `control-final.log`). Center and rate changes advanced the sample counts. A 50 kHz VFO offset and a rejected 123 S/s command each left the LO unchanged. Retuning Pluto to 915 MHz left RTL-SDR receiving at 100 MHz.

```sh
CHROMASDR_TEST_FILTER='radio soak hardware' CHROMASDR_SOAK_SECONDS=90 \
  CHROMASDR_SOAK_MODE=wfm CHROMASDR_SOAK_RTL_HZ=107500000 \
  NSUnbufferedIO=YES caffeinate -i .build/release/ChromaSDRTests
CHROMASDR_TEST_FILTER='control API hardware' CHROMASDR_CONTROL_HARDWARE=both \
  NSUnbufferedIO=YES .build/release/ChromaSDRTests
```

### Live audio and UDP

At 107.5 MHz WFM and 225,001 S/s, the RTL-SDR produced interrupted speech and 160,781 dropped speaker frames. Speech was continuous at 2.048 MS/s. With the [revised queue](performance.md#bounded-speaker-queue), 48 and 96 kHz speaker output at 225,001 S/s showed zero drops through 5,210,112 input samples. Speech was audible in macOS system audio. This check did not measure acoustic output.

With speakers muted, **Network → UDP Audio** sent 48 kHz stereo S16LE to `127.0.0.1:7355`. The app counted 608,172 frames in 2,436 packets and zero failures. An independent listener logged exactly 2,436 packets and 2,432,688 bytes at −17.6 dBFS RMS. It received no further packets during 77.177 s after disable (`udp-7355.log`).

### Pluto sample delivery

With one Pluto pane in FM at 1.5 GHz and audio off, readback showed 30.72 MS/s and 20 MHz bandwidth. The app processed 39,075,840 samples in 6.209 s (6.29 MS/s) with zero reported queue loss. At a requested 3.072 MS/s the device reported 3,071,999 S/s and 3,072,000 Hz bandwidth. The count advanced by 11,304,960 samples in 3.662 s with zero reported gaps. These short display intervals show why queue counters and rate readback alone cannot establish throughput.

On the revised app, both the sidebar and active status showed **Slow RX · 20%** at 30.72 MS/s. Diagnostics measured 6.185 MS/s (20.1%) over 2.00 s with zero queue loss or gaps. Switching to 3.072 MS/s during reception cleared the warning. The app measured 3.073 MS/s (100.0%) over 2.04 s and reported one rate-change gap with zero dropped samples.

The packaged app then ran both radios in FM for over a minute. Both continued after **Refresh Devices** and stopped normally. At 00:36:07.603 UTC, Pluto showed 3.073 MS/s (100.0% of 3.072 MS/s), zero lost samples and only the earlier rate-change gap. At 00:36:14.377 UTC, the RTL-SDR at 107.5 MHz showed 3.176 MS/s (99.3% of 3.2 MS/s), 201,916,416 samples and zero gaps or drops.

### Markers, history and capture

At 107.5 MHz, **At Peak** put [marker A](spectrum-interaction.md#compare-two-frequencies) at 107.499500 MHz. Entering 107.750000 MHz for B gave B − A of +250,500 Hz. Both live and saved levels appeared. **Tune VFO** moved the channel to B without changing the receiver center. Setting A on the waterfall at 108.000489 MHz gave −250,489 Hz, unchanged by zoom.

Activity Atlas saved five traces. One was applied as a reference and cleared. A `ci8` SigMF capture held 9,273,344 complex samples at 2.048 MS/s. Playback reached 4.53/4.53 s and supported replay and pause. The data matched the metadata’s SHA-512. Switching from RTL-SDR to Pluto and back restored 2.048 MS/s.

After trimming was implemented, the signed app repeated the −74.5 dBFS one-shot test on the RTL-SDR at 107.5 MHz FM and 1.024 MS/s. The app reported **Clip saved · 0.250 s**. The native file held exactly 256,000 complex samples with a matching SHA-256 and no indexed gaps or drops. **Receiver Diagnostics** measured 1.023 MS/s, 99.9% of nominal over 2.05 s, with zero queue loss.

### Duplex Lab on Pluto

Opening the stale USB address failed with −19. A manual refresh found the same serial at a new address. In [Duplex Lab](duplex-ui.md), changing profiles cleared both acknowledgements. Expiry of a five-second permit dismissed the confirmation and reported verified TX shutdown.

Each row below used a separate explicit confirmation with **Authorized Lab OTA**, 0 dB external attenuation, 2,097,152 S/s, 2,097,152 Hz bandwidth, port A and FDD. The board reported `ad9363a`, firmware `v0.39-dirty`.

| Confirmation (UTC) | TX LO and waveform | Duration and complex samples | TX gain | Result |
|---|---|---|---|---|
| 00:15:46.440 | 2.4 GHz, zero I/Q | 100 ms, 209,715 | −89.75 dB | `burstComplete`, TX off verified |
| 00:16:40.440 | 1.5 GHz, +100 kHz complex tone at −20 dBFS | 250 ms, 524,288 | −30 dB | `burstComplete`, TX off verified |
| 00:22:17.840 | Same tone, new permit after RTL-SDR recovery | 250 ms, 524,288 | −30 dB | TX off verified |

Independent libiio reads at 00:16:01, 00:17:22 and 00:22:50 UTC showed −89.75 dB TX gain, port A and all four DDS outputs at zero (`zero-readback.log`, `tone-readback.log`, `tone2-readback.log`). Pluto’s RX monitor saw both peaks at 1,500.100864 MHz.

| Tone | Before request | During request | Peak rise |
|---|---|---|---|
| First | −83.7 dBFS, 1,157 frames | −26.7 dBFS, 36 frames | +57.0 dB |
| Second | −82.9 dBFS, 1,013 frames | −24.0 dBFS, 35 frames | +58.9 dB |

Internal coupling can contribute. These readings establish neither radiated power nor antenna-path reception.

### RTL-SDR sample repetition

The simultaneous external capture for the 00:16:40.440 UTC tone was unusable. At 1,499.9 MHz, 2.048 MS/s and 32.8 dB readback (32 dB requested), it contained 64,225,280 complex samples in 31.36 s with zero indexed gaps or drops. Every sample after the first 1,880 repeated the sample exactly 1,880 positions earlier. The [offline check](hardware-setup.md#check-a-saved-rtl-sdr-burst) reported no match. The recording cannot establish whether the tone reached the antenna.

All 14 independent `rtl_sdr` captures reproduced that period across gain, frequency and rate changes, including four synchronous reads. A single volatile `libusb_reset_device` at 00:19:28 UTC targeted only the exclusively claimed RTL-SDR by serial. All seven subsequent native captures contained fresh data. Some had just two distinct I values, so low amplitude alone cannot identify this fault.

A separate Swift replay fed those files to `RTLStreamGuard` in 65,536-byte transfers. It held the first suspect block and rejected 14/14 stale files on block two before publishing samples. It accepted every block in all 7 recovered files. The check targets the observed 1,880-pair cadence across transfers. It accepts isolated repeats, silence and quantized steady tones.

After recovery, **⌘F** tuned the RTL-SDR to 107.5 MHz at 1.024 MS/s. Before clip trimming, a −74.5 dBFS one-shot capture disarmed automatically and saved 294,912 samples (288 ms) with zero reported gaps or drops and a matching SHA-256. At 1,499.9 MHz and 2.048 MS/s, the entered gain, tuner readback and capture metadata all showed 32.8 dB.

### Independent tone check

The RTL-SDR preflight contained 205 distinct blocks in 3.28 s. Refreshing discovery while both receivers were active left them running with zero indexed gaps. Counts advanced by 124,682,240 samples on the RTL-SDR at 1,499.9 MHz and 20,824,064 on Pluto at 1,500 MHz.

The second tone’s external recording contained 51,085,312 complex samples in 24.944 s at 2.048 MS/s. SHA-256 matched, indexed losses were zero and none of 6,793 blocks repeated the FIFO pattern. Within ±5 kHz and ±1 s of the trigger, the best four consecutive 16 ms windows rose only 3.88 dB above the larger of baseline and nearby spectrum, below the required 10 dB. A line in the guard band was already present before the burst (+7.21 dB) and remained afterward (+7.84 dB). The [offline verifier](hardware-setup.md#check-a-saved-rtl-sdr-burst) found no external match (`tone2-iq.json`, `tone2-details.log`).

## Receiver workspace checks

On 2026-12-18, `swift build --jobs 3` and `swift build --jobs 3 -c release` produced the runners `.build/debug/ChromaSDRTests` and `.build/release/ChromaSDRTests`. The full debug run completed at 07:36 Shanghai time using the binary built before the layout and accessibility changes to `ReceiverPane.swift`, `RecordingBrowser.swift` and `FrequencyManagerSheet.swift`.

| Build | Default and focused tests | [Native UI checks](testing.md#control-api-and-ui) |
|---|---|---|
| Initial workspace update | 839/839 in debug and release | 4/4 release |
| After layout and accessibility changes | 839/839 release, 24/24 focused debug | 4/4 in debug and release |
| After empty-library fix | 839/839 release, 5/5 debug library cases | 5/5 in debug and release |

The 24 debug checks used the filters `frequency manager` (11), `recording library` (5), `control API telemetry` (4), `receiver frequency fields`, `recording workspace`, `spectrum refreshes` and `spectrum scale and zoom` (one each). On the initial release runner, repeated checks passed 12/12 for `spectrum refreshes` and 30/30 for `recording workspace`.

The empty-library fix changed only `RecordingBrowser.swift` and `RecordingUISmokeTests.swift`. Debug used `swift build --jobs 4 --product ChromaSDRTests`. The [recording UI filter](recording-ui-validation.md) passed 2/2, including an accessibility check for empty, filtered and unreadable libraries. The other three filters passed 1/1 each. All 187 Swift sources and `Package.swift` matched before and after the final release checks.

### Tuning and playback

Manual macOS checks started at `b54a4c6`. That build showed persistent frequency errors, repeated controls, excessive window height and stalls with two receivers. With speaker monitoring muted, the RTL-SDR at 107.5 MHz in WFM recorded 413,184 stereo WAV frames at 48 kHz (8.608 s) with zero reported drops.

The revised [workspace](receiver-workspace.md) opened at 1,280×820 points. Space started the simulator, **⌘F** followed by `101.1` and Return tuned it to 101.1 MHz, and Space stopped it. Correcting an invalid center to 103.5 MHz cleared its error. Entering 908 MHz for VFO 2 showed the allowed range in MHz. Correcting it to 103.8 MHz cleared the error and left the receiver center at 103.5 MHz.

On the [spectrum](spectrum-interaction.md), Option-click tuned the VFO to 99.625634 MHz while the receiver stayed at 100 MHz. At 2.72× zoom, dragging moved the lower edge from 99.425244 to 99.564070 MHz. **Add** in Frequency Manager saved the VFO. After **Tune Selected VFO** in the context menu moved it to 100.065980 MHz, recall restored 99.625634 MHz.

On the stopped simulator, **Scan Band** opened **Sensing**. **Show All 13 Signals** exposed the last result, which tuned to 95.787500 MHz. Selecting the RTL-SDR cleared the results.

With the simulator muted, **⇧⌘R** recorded a WAV. **⇧⌘O** opened the [recording library](recordings-browser.md) with both captures. Searching for `107.5 MHz` returned one result. Return opened the RTL-SDR WAV paused. The tester muted the player, started and paused playback, then moved the playhead to 4.56 s. **Done** preserved the search.

An empty list stalled accessibility inspection. The revised browser showed **No Recordings Yet** in about one second on a fresh launch and after both radios stopped. Refresh and dismissal worked. With a new RTL-SDR WAV, **No Matches** disabled **Open**. Searching for `107.5 MHz` selected the WAV and Return opened it paused. **Done** and refresh kept the selection. Switching from **I/Q** back to **Audio** restored it.

**⇧⌘I** saved 837,632 simulator frames at 240 kS/s. Filtering for I/Q and pressing Return played all 3.49 s with audio off and zero reported queue loss. A separate probe delayed the recorder’s stop response and submitted another buffer. At `b54a4c6` this lost the recording URL. The revised capture actor ignored the late buffer and returned a readable one-frame recording.

### Recorded broadcast in the app

**Connect Remote…** received the [looped Cambridge recording](wfm-stereo-rds-design.md#paced-rtl_tcp-replay) over local rtl_tcp at 96 MHz and 2.048 MS/s in WFM. The pane showed stereo, PI `C41A`, PTY `09`, PS `BBC Camb`, full RadioText, TP and M/S set and TA changing from No to Yes. One CRC error appeared at a loop boundary. **⌘F** to a blank 97.5 MHz cleared the station. Returning to 96 MHz restored all fields with 141 groups, 566 blocks and zero block errors at the reading. Disconnect returned to the simulator, cleared RDS and restored the default scale and zoom.

A repeat using `uv run --python 3.12 scripts/rds-gui-replay.py` verified the revised **Radio → WFM · Stereo / RDS** panel. Five rows showed readable labels, stereo, PI `C41A`, PS `BBC Camb` and complete RadioText. The snapshot showed 101 valid groups and zero block errors.

### Live receivers

In two live panes, stepping Pluto from 2.4 to 2.4001 GHz in FM left the RTL-SDR at 107.5 MHz in WFM. Both waterfalls advanced and the tester used **Fit Signal**. Diagnostics showed 85,065,728 RTL-SDR samples and 37,273,600 Pluto samples. Both reported zero queue loss. Pluto marked one gap at the retune. The RTL-SDR showed no pilot and RDS remained in the waiting state. The tester stopped the receivers separately.

At 1,280×820 points, **Dual Rows** gave each radio a pane under 420 points tall. Settings started collapsed and opened independently. **Dual Columns** restored the regular controls.

In separate release tests, the hardware Control API cases passed 3/3 and simultaneous WFM passed 1/1. Overlap was 30.007764709 s. The RTL-SDR at 107.5 MHz delivered 61,505,536 samples and Pluto at 2.4 GHz delivered 63,127,552. Both stopped with zero indexed gaps or drops. Neither reported a pilot, stereo lock or an RDS group.

## Earlier integrated software verification at `e27ff04` · 2026-12-18

SHA-256 checks of all 196 files in the build manifest (`Package.swift`, sources and scripts) matched `main` at `e27ff04`. The release test executable stayed identical through packaging and the replays. The builds emitted the existing Command Line Tools linker search-path warnings. The default runs had no `CHROMASDR_*` or `SWIFTPM_BUILD_DIR` overrides. The [two-hour FM](#two-hours-of-simultaneous-fm) and [two-hour WFM](#two-hours-of-simultaneous-wfm) runs used earlier builds. The [follow-up hardware checks](#physical-retune-and-shutdown-checks) used the integrated release runner.

| Commands from the repository root | Result |
|---|---|
| `swift build --jobs 3` and `.build/debug/ChromaSDRTests` | **823/823 passed** |
| `swift build --jobs 3 -c release` and `.build/release/ChromaSDRTests` | **823/823 passed** |
| `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='recording UI' .build/release/ChromaSDRTests` | [Recording and playback](recording-ui-validation.md) passed 1/1 offscreen. |
| `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='control API UI' .build/release/ChromaSDRTests` | Listener controls passed 1/1 offscreen. |
| `bash -n` on each of the 11 shell scripts in `scripts/` | All passed. |
| `scripts/build-app.sh`, `plutil -lint dist/ChromaSDR.app/Contents/Info.plist` and `codesign --verify --strict dist/ChromaSDR.app` | Built the release app and verified its plist and ad hoc signature. |

### Recorded signals and file exchange

All **20/20** additional release cases passed. The commands below use local copies of the pinned recordings. Replace the paths with the files described in [Testing](testing.md#recorded-signals-and-live-radios).

```bash
CHROMASDR_RDS_CAMBRIDGE_IQ=/path/to/iq-fm-96M-240k.dat \
  CHROMASDR_RDS_CAMBRIDGE_WIDEBAND_IQ=/path/to/iq-fm-97M-3.6M.dat \
  CHROMASDR_RDS_SUSTAINED=1 CHROMASDR_TEST_FILTER='RDS Cambridge' .build/release/ChromaSDRTests
CHROMASDR_MOTION_RADAR_DIR=/path/to/radar CHROMASDR_TEST_FILTER='motion radar replay' .build/release/ChromaSDRTests
uv run --python 3.12 scripts/interchange-replay.py --runner "$PWD/.build/release/ChromaSDRTests"
scripts/ax25-broadcast.sh /path/to/TNC_Test_2.iso
scripts/sstv-replay.sh /path/to/originals
```

The [Cambridge tests](wfm-stereo-rds-design.md#recorded-broadcast-results) passed 3/3 including 81,720 complete groups over two hours of accelerated signal time. [Motion clips](motion-validation.md) passed 3/3, [I/Q exchange](interchange-validation.md) 5/5, [AX.25 and DTMF](ax25-validation.md) 6/6 and [Robot 36](sstv-validation.md) 3/3.

The separate [paced rtl_tcp check](wfm-stereo-rds-design.md#paced-rtl_tcp-replay) delivered the 20 s recording through the app twice. Both runs published 227 groups without a block error. Paused retunes cleared station metadata and stereo lock. Changing VFO selection retained the tuned slice’s history, while a delayed block at the previous sample rate could not restore stale data.

For the focused release checks, set both Cambridge paths above, leave `CHROMASDR_RDS_SUSTAINED` unset and supply each name via `CHROMASDR_TEST_FILTER`. The case-insensitive name filters overlap. `'RDS '` (including a trailing space) passed 55/55, `WFM` 24/24, `receiver processor` 8/8, `VFO` 17/17, `control API telemetry` 4/4, `rtl_tcp` 9/9 and `SpyServer` 12/12.

The earlier isolated tree `d77164e0c85f3bb8c638059715f8a46897d290f4` passed 798/798 in debug and release. It included packet and tone changes and the initial full-block motion detector, before the FFT boundary correction.

## Broadcast metadata and integrated builds · 2026-12-17

These checks ran from 15:44:08 to 15:58:04 UTC during the first dual-radio run, before the USB and duplex shutdown fixes below. The standard test passes used no `CHROMASDR_*` environment overrides. The Command Line Tools linker emitted its existing missing search-path warnings.

| Commands | Result |
|---|---|
| `swift build` and `swift run ChromaSDRTests` | Debug build passed, **767/767 tests passed**. |
| `swift build -c release` and `swift run -c release ChromaSDRTests` | Release build passed, **767/767 tests passed**. |
| `scripts/rds-broadcast.sh --wideband` | **2/2 passed** using two digest-checked Cambridge broadcast recordings. |
| `bash -n scripts/ota-validation.sh` and `bash -n scripts/rds-broadcast.sh` | Both scripts passed syntax checks. |
| `scripts/build-app.sh` | Built and ad hoc signed the release bundle. |
| `plutil -lint dist/ChromaSDR.app/Contents/Info.plist` and `codesign --verify --strict dist/ChromaSDR.app` | Both passed. |
| `git diff --check` | Passed. |

The [recorded broadcast checks](wfm-stereo-rds-design.md#recorded-broadcast-results) recovered 227 BBC Camb groups with PI C41A, complete RadioText and a traffic announcement change from 20 seconds of I/Q. The wideband recording yielded 39 BBC Camb, 38 Cam FM and 38 Radio 1 groups through separate VFO tunings. The [accelerated two-hour replay](wfm-stereo-rds-design.md#accelerated-replay-with-a-tuning-offset) recovered 81,720 complete groups, with one partial-group error per recording join.

The [local field survey](wfm-stereo-rds-design.md#local-field-survey) found weak pilot candidates and no complete RDS groups in 54 seconds of longer RTL-SDR captures. An independent CRC check agreed. The successful metadata decodes above came from recorded broadcasts.

### Radio snapshot

An isolated export of tree `00221a4f132425760c83fe60b8b99a9998bb262a` included the queued RTL input and Pluto shutdown changes, before the [Pluto queue expansion](#pluto-queue-pressure-and-recovery). Both default suites passed without hardware overrides from 17:36:25 to 17:58:26 UTC on December 17.

| Commands | Result |
|---|---|
| `swift build --jobs 3` and `swift run --jobs 3 ChromaSDRTests` | Debug build passed, **775/775 tests passed**. |
| `swift build -c release --jobs 3` and `swift run -c release --jobs 3 ChromaSDRTests` | Release build passed, **775/775 tests passed**. |

## Concurrent RTL-SDR and Pluto reception · 2026-12-17–18

The [timed hardware test](multi-device-design.md#sustained-reception) used one optimized process and two independent USB adapters. RTL-SDR was tuned to 107.5 MHz at 2.048 MS/s and Pluto to 2.4 GHz at 2.097152 MS/s. Each adapter fed a 2,048-point FFT and an FM demodulator. The first 15-second run passed with 15.006575 s of overlap, 30,769,152 RTL and 31,703,040 Pluto complex samples, zero host-queue gaps or dropped samples, and cleared device readbacks on stop.

### Two hours of simultaneous FM

The release run started at 15:18:29 UTC and finished at 17:18:30 UTC on December 17. The two streams overlapped for **7,200.004601 s**, reached the deadline on fresh buffers and stopped cleanly. For isolation during subsequent builds, the run used a copy of the release executable with `caffeinate -i -w` attached to its PID. Reproduce it from the package root with the equivalent foreground command.

```bash
CHROMASDR_TEST_FILTER='radio soak hardware' CHROMASDR_SOAK_SECONDS=7200 \
  CHROMASDR_SOAK_RTL_HZ=107500000 caffeinate -i .build/release/ChromaSDRTests
```

| Measurement | RTL-SDR | Pluto |
|---|---:|---:|
| Buffers processed | 447,294 | 920,215 |
| Complex samples | 14,656,929,792 | 15,076,802,560 |
| Audio frames at 48 kHz | 343,521,793 | 345,080,626 |
| Host queue discontinuities / dropped samples | 0 / 0 | 0 / 0 |
| Longest interval between processed buffers | 89.67 ms | 110.17 ms |
| Effective MS/s, first hour | 2.039337 | 2.091315 |
| Effective MS/s, second hour | 2.032018 | 2.096615 |
| Effective MS/s, entire run | 2.035678 | 2.093965 |
| Overall shortfall against nominal rate | 0.602% | 0.152% |
| Lowest one-minute throughput, % of nominal | 97.30% | 98.30% |

The sample counters start before the bounded queues. They detect losses between the adapters and the DSP consumers. The effective rates divide each device's sample count by its own elapsed time. The deficits cannot be assigned to the ADC, USB transport or driver using these counters. A retrospective check of all 244 reports found at most one frame of error relative to the received sample count times 48,000 divided by the configured rate. The current harness enforces a two-frame tolerance.

One-minute `ps` snapshots showed median resident memory falling from 14.02 to 12.84 MiB and median process CPU rising from 19.4% to 50.6% across the two hours (60 and 59 samples, excluding startup). The highest observations were 16.03 MiB and 55.3% CPU. The RTL rate deficit grew from 0.423% to 0.780% between hours and reached 1.678% in the final 15 minutes. Pluto's hourly deficit fell from 0.278% to 0.026%. Both rates dipped in minute 37, but their correlation across all 120 minute intervals was weak (Pearson r = 0.19). CPU growth alone does not establish the cause.

The macOS power log had no sleep or wake event during the run. An independent timer monitored the last 6,205 s. Elapsed continuous and awake clocks agreed within 0.01 ms over that interval and UTC differed by 12 ms. Neither host sleep nor the measured clock drift explains the rate shortfalls.

### Live WFM and VFO checks

The updated WFM demodulator ran with FFT on both devices for 120.003952 s of overlap. RTL-SDR processed 245,235,712 complex samples and 5,747,713 stereo frames. Pluto processed 251,854,848 samples and 5,764,501 stereo frames. Both stopped cleanly with zero host gaps or drops. Neither reported pilot lock or valid RDS groups.

```bash
CHROMASDR_TEST_FILTER='radio soak hardware' CHROMASDR_SOAK_SECONDS=120 \
  CHROMASDR_SOAK_RTL_HZ=107500000 CHROMASDR_SOAK_MODE=wfm caffeinate -i .build/release/ChromaSDRTests
caffeinate -i .build/release/ChromaSDRStress --device rtlsdr --frequency 107500000 \
  --rate 2048000 --slices 2 --seconds 30 --cycles 1
```

The separate RTL-SDR stress run delivered 65,011,712 complex samples. The FM and WFM slices each processed 1,984/1,984 buffers. The bank's 99th percentile processing time was 7.097 ms, with zero indexed gaps or dropped samples.

### RTL-SDR USB read comparison

The first run used synchronous RTL reads. The native RTL-SDR utilities compared these with queued asynchronous reads at the same 2.048 MS/s and 65,536 bytes per block. Each command ran once with `-S` and once without it. The counter test was stopped after 60 seconds.

| Command | Synchronous (`-S`) | Asynchronous |
|---|---:|---:|
| `rtl_test -s 2048000 -b 65536` | 63 losses per million reported | 0 reported |
| `rtl_sdr -f 107500000 -s 2048000 -b 65536 -n 122880000 /dev/null` | 60.199199 s, 99.6691% of nominal | 60.000714 s, 99.9988% of nominal |

The 8-bit test counter wraps every 256 values, so losses of a whole number of wraps can go undetected. The fixed-count RF timings exclude startup and teardown. These checks measured throughput at fixed settings. Later [retune tests](#concurrent-reception-and-recording) exposed a cancellation crash that led to serialized reads for librtlsdr 0.9.

The updated Swift adapter delivered 122,880,000 complex samples across 3,750 callback intervals in 59.999762 s. The longest interval was 29.90 ms. Five start, retune and stop cycles changed from 107.5 MHz at 2.048 MS/s to 90.1 MHz at 1.024 MS/s, with no stale frames, indexed gaps or drops. Stops took 32.22–32.39 ms. The live RTL control test passed 1/1. Repeating the 30-second VFO command with queued reads processed 64,880,640 samples and 1,980/1,980 buffers per slice, with zero host gaps or drops and an 8.470 ms 99th percentile.

### Pluto queue pressure and recovery

The first extended WFM attempt with asynchronous RTL input ran from 17:35:02 to 17:45:39 UTC on December 17 while other builds were active. The test stopped both receivers at a Pluto discontinuity at sample 1,314,439,168. Two indexed blocks (32,768 complex samples) were missing. At minute ten, cumulative delivery was 99.999% for RTL and 98.786% for Pluto. The worst Pluto minute delivered 94.075%. The 95% cumulative limit and zero-gap requirement stayed in force.

Short diagnostics on the same Pluto at 2.097152 MS/s isolated two queues.

| Controlled pause | Original | Revised |
|---|---|---|
| 320 ms in the consumer after eight blocks | 32 × 16,384 host samples. Three trials lost 9, 8 and 10 blocks. | 64 blocks (8 MiB Float I/Q, 500 ms). Three trials lost zero. |
| 80 ms after 64 native reads and every 128 thereafter, two 5 s trials | Four libiio blocks. Delivery was 95.835% and 95.983% of nominal. | Sixteen blocks (1 MiB raw, 125 ms). Delivery was 100.001% and 100.002%. |

All four native timing trials had zero host gaps. They measure delivery before and after changing queue depth without establishing an exact hardware loss count. The receiver consumes available blocks immediately.

The revised release build passed 34 Pluto, seven RTL async, five duplex probe and three simulator soak tests, plus the live Pluto control test. Three more 320 ms pauses passed with no drops. A deliberate 600 ms pause produced one discontinuity and 278,528 missing samples. Each 2.400→2.401 GHz retune delivered one in-flight block followed by four blocks with the new frequency tag in 86.7–87.7 ms. This checked labels only. Stops took 7.97–8.10 ms and cleared readback. A dual WFM pilot overlapped a release build for 30.003572 s with zero indexed losses.

### Two hours of simultaneous WFM

With queued RTL reads and the revised Pluto queues, the fixed-frequency release build of `94b1620` ran from 17:56:12 to 19:56:12 UTC on December 17. Both FFT and stereo WFM paths reached **7,200.002697 s** of overlap and cleared readback on stop. As in the FM run, an isolated copy ran with `caffeinate -i -w` attached to its PID. The equivalent foreground command is

```bash
CHROMASDR_TEST_FILTER='radio soak hardware' CHROMASDR_SOAK_SECONDS=7200 \
  CHROMASDR_SOAK_RTL_HZ=107500000 CHROMASDR_SOAK_MODE=wfm caffeinate -i .build/release/ChromaSDRTests
```

| Measurement | RTL-SDR | Pluto |
|---|---:|---:|
| Buffers | 450,003 | 918,690 |
| Complex samples | 14,745,698,304 | 15,051,816,960 |
| Stereo output frames at 48 kHz | 345,602,305 | 344,508,751 |
| Host queue discontinuities / dropped samples | 0 / 0 | 0 / 0 |
| Longest interval between processed buffers | 183.51 ms | 166.38 ms |
| Effective MS/s, first hour | 2.048002 | 2.088855 |
| Effective MS/s, second hour | 2.048005 | 2.092125 |
| Effective MS/s, entire run | 2.048004 | 2.090490 |
| Delivery as % of nominal, entire run | 100.0002% | 99.6823% |
| Lowest one-minute throughput, % of nominal | 99.9845% | 96.4713% |

All 244 reports were within one audio frame of the expected output for the samples received. Neither receiver indicated pilot presence, stereo lock or valid RDS groups. See [recorded broadcast results](wfm-stereo-rds-design.md#recorded-broadcast-results) for confirmed metadata.

Across 119 one-minute `ps` observations, median resident memory changed from 20.61 to 20.41 MiB between hours and median CPU fell from 69.35% to 48.9%. Peak readings were 33.81 MiB and 94.4% CPU. Continuous and awake clocks agreed within 0.01 ms over 7,199 s. Minute-by-minute delivery rates correlated weakly between radios (r = 0.13). The indexed counters cannot determine the cause of Pluto's 0.3177% delivery shortfall or quantify any loss before indexing.

### Retune boundaries

The retune changes were isolated from the fixed-frequency WFM executable. Pluto closes the old native stream before reprogramming the radio. Each source keeps its own frequency and rate. Both adapters mark the first block after a restart as discontinuous while preserving the exact host sample index. Consumers can reset filters without counting fabricated dropped samples. Unchanged tuning and DSP-only edits keep the stream running.

RTL reconfiguration waits for the current read to complete, programs the tuner and flushes the USB FIFO before issuing a new read. The gated tests check stale bytes, readback, blocked reads, concurrent stop, a full Pluto queue, and failed writes and FIFO resets. Motion analysis clears pre-roll and partial FFTs on an explicitly marked empty buffer. Unmarked empty buffers leave that state unchanged.

An isolated export of `11bc6d2` with the retune and empty-marker changes passed `swift build -c debug --jobs 2 --product ChromaSDRTests` and the equivalent release build. Running each binary with `CHROMASDR_TEST_FILTER` passed `RTL async` 10/10, `bias tee` 6/6, `pluto` 37/37, `radio soak` 3/3, `duplex probe` 5/5, `motion` 39/39 and `spectrum` 27/27. Twenty-four repeats of the ten RTL and three Pluto queue/retune cases passed 312/312 in each configuration.

### Physical retune and shutdown checks

A separate Pluto diagnostic alternated 2.400 GHz at 0 dB gain with 2.401 GHz at 65 dB, both at 2.097152 MS/s. It paused consumption for 100 ms before every fourth switch. For each of 24 switches it compared 40 newly tagged blocks with median power in the final 16 blocks of each state (about −88 and −61.5 dBFS). A block counted toward a state when its power was at least 6 dB closer to that median. Intermediate blocks include settling.

| Pluto driver | Blocks closer to previous level | Intermediate | Closer to new level | Median time to first new tag |
|---|---:|---:|---:|---:|
| Original stream retained (`94b1620`) | 13 | 22 | 925 | 61.85 ms |
| Stream replaced (`481c1f1`) | 0 | 14 | 946 | 75.75 ms |

The revised driver produced 24 restart markers and zero indexed drops. A further 12 switches alternating 2.097152 and 3.072 MS/s produced 12 markers, zero drops, six intermediate blocks and 474 closer to the new level. This power comparison cannot rule out every stale sample.

Three start/stop cycles per radio each produced one marker for manual gain, one for +10 ppm correction and one on restoring defaults. Identical and FFT-only updates produced none. Indices remained contiguous. Exact readback comparisons in the initial diagnostic rejected Pluto's 3,071,999 Hz rate and 2,400,023,998 Hz corrected LO. Both passed the existing control test tolerances of 1 Hz and 2 Hz respectively.

When stopping immediately after restoring gain, libiio printed `Unable to enable buffer: Bad file descriptor (9)` during 4/4 cancellations. It printed no warning in 12 stops after consuming one, four or eight blocks from the new stream. All 16 stops cleared readback without a device error, and all subsequent opens succeeded. The final independent Pluto control check passed 1/1. Stop still cancels a pending read promptly.

The integrated `e27ff04` release runner passed the two device control checks and the two-pane check **3/3**. A final WFM and FFT pass overlapped for **60.003623 s**, delivering 122,945,536 RTL and 126,025,728 Pluto complex samples with zero indexed gaps or drops. Both stopped cleanly. No pilot, stereo lock or valid groups were reported.

```bash
CHROMASDR_CONTROL_HARDWARE=both CHROMASDR_TEST_FILTER='control API hardware' .build/release/ChromaSDRTests
CHROMASDR_TEST_FILTER='radio soak hardware' CHROMASDR_SOAK_SECONDS=60 \
  CHROMASDR_SOAK_RTL_HZ=107500000 CHROMASDR_SOAK_MODE=wfm caffeinate -i .build/release/ChromaSDRTests
CHROMASDR_CONTROL_HARDWARE=pluto CHROMASDR_TEST_FILTER='control API hardware' .build/release/ChromaSDRTests
```

## Authorized Pluto zero-I/Q bursts · 2026-12-17–18

The [preflight and explicit burst commands](hardware-setup.md#transmitter) used the authorized lab policy with 0 dB external attenuation. The connected AD9363A reported firmware v0.39-dirty, a 2.4 GHz LO, 2.097152 MS/s, 2.097152 MHz bandwidth, −89.75 dB TX gain, port A and FDD. Validation issued and disarmed a permit with `validation_only=true tx_burst=false`.

One separate invocation sent 209,715 complex zero samples (100 ms requested). The release probe reported `TX software shutdown completed: burstComplete`. Independent `iio_attr` readbacks showed `hardwaregain=-89.75 dB` and `raw=0` on all four DDS outputs. These readings verify transmitter cleanup. This run measured neither external RF power nor leakage.

After the first burst, the probe was tightened to require explicit setup and attenuation for both actions. The command now verifies the selected serial before requesting a permit and checks the cached shutdown report before declaring preflight success. Thirty-one malformed invocations of the rebuilt executable failed before discovery. `bash -n scripts/ota-validation.sh` and an isolated argument comparison confirmed that both script stages share the serial selector, waveform and all burst settings, including overrides.

### RX monitor shutdown regression

On December 18 the monitored preflight passed. The following monitored zero-I/Q process exited 139 during shutdown. The crash report showed `iio_stream_destroy` running concurrently with `iio_stream_get_next_block` on the same RX stream. Independent readbacks showed −89.75 dB gain and zero on all four DDS outputs after the failure.

Shutdown now cancels the blocking read and waits for the borrowed I/Q block to finish copying before freeing the stream, channel mask or context. Concurrent stop callers all receive the same shutdown report. The blocked-read and multiple-waiter tests each passed 30 consecutive release runs. The focused debug and release suites passed 33/33 Pluto, 5/5 duplex probe and 3/3 radio soak tests.

On the corrected release build, the live Pluto control test passed retuning and rate changes. A dual WFM restart passed with 10.005366 s overlap. Both [probe commands](hardware-setup.md#transmitter) were then invoked with `--monitor-rx --serial SERIAL` for the same board. Preflight reported `disarmed`. One separately authorized 100 ms zero-I/Q burst exited 0 with `burstComplete`, and the RX monitor measured +0.879 dB against baseline. Independent checks again returned −89.75 dB and four zeros.

```bash
# Set PLUTO_URI to the board address from iio_info -S usb.
iio_attr -u "$PLUTO_URI" -o -c ad9361-phy voltage0 hardwaregain
iio_attr -u "$PLUTO_URI" -o -c cf-ad9361-dds-core-lpc 'altvoltage*' raw
```

## Environment — 2026-12-15

- macOS 27.2 on Apple silicon.
- Apple Swift 6.4.2 Command Line Tools; full Xcode is not installed.
- Swift Package app target builds with the installed SDK.
- Swift Testing and XCTest are unavailable in this toolchain; the package uses its own executable test runner.

## Hardware Discovery · 2026-12-15

- Pluto-compatible board: `iio_info -S usb` reports `0456:b673`.
- RTL-SDR: the `rtl_test` utility reports `Generic, RTL2832U` with a Rafael Micro R820T/2 tuner.
- The generic `system_profiler SPUSBDataType` output was empty, so native SDR tools are the authoritative discovery check.

## Feature expansion and Pluto duplex · 2026-12-15

The user explicitly authorized transmission and over-air testing and confirmed the antennas were configured. Validation progressed from a zero-I/Q burst to a conservative 1.5001 GHz tone monitored by the Pluto RX chain and an external RTL-SDR.

The following commands are the December 15 record. The current [probe commands](hardware-setup.md#transmitter) require an explicit physical setup declaration and external attenuation.

| Command | Result |
|---|---|
| `swift run ChromaSDRTests` | **195/195 passed** in debug after the authorized-lab policy and OTA tooling. |
| `swift run -c release ChromaSDRTests` | **195/195 passed** after a clean release build. |
| `scripts/stress.sh --seconds 1 --sessions 2 --cycles 2 --record-dir /tmp/chromasdr-stress-final` | 2 sessions, 4 cycles, 2,830,336 samples, 4 recordings verified, zero gaps/discontinuities. |
| `swift run ChromaSDRProbe --parallel --seconds 3 --frames 4` | RTL 131,072 samples and Pluto 65,536 samples; zero observed queue gaps on both. |
| `swift run ChromaSDRDuplexProbe --validate-only` | Rev.B/v0.39-dirty preflight passed: AD9363A, 2.4 GHz, 2.097152 MS/s, −40 dB, port A, FDD, 4-byte I/Q; permit issued and disarmed. |
| `swift run ChromaSDRDuplexProbe --transmit --waveform silence --duration 0.1` | Real finite TX-buffer cycle completed; `TX software shutdown completed: burstComplete`. |
| `swift run -c release ChromaSDRDuplexProbe --transmit --waveform silence --duration 0.1` | Optimized build completed the same zero-I/Q TX cycle and verified TX-off. |
| `scripts/build-app.sh` | Release bundle built and ad hoc signed. |
| `plutil -lint dist/ChromaSDR.app/Contents/Info.plist` | OK. |
| `codesign --verify --deep --strict --verbose=2 dist/ChromaSDR.app` | Valid on disk; satisfies its designated requirement. |
| Packaged app launch | Process stayed running; 2940×1912 screenshot captured; exited cleanly after smoke test. |

Live Pluto testing exposed and fixed several Rev.B-specific issues: libiio 1.x error pointers are negative-address encoded; `iio_buffer_close` and block/start/stop calls require the `iio_buffer_stream*` from `iio_buffer_open`, not the device-owned buffer; TX rate/bandwidth attributes are `sampling_frequency`/`rf_bandwidth`; gain is `hardwaregain`; the scan-format string can contain a non-printable control byte; and a completed finite stream can return `EBADF` from cancel/stop after it has already stopped. Cleanup now treats those `EBADF` results as benign only when every later TX-off check succeeds.

Final review fixes added bounded/cancellable remote connect and header reads, merged remote preservation across refresh, watchdog coverage before blocked TX startup, exact sample digest/count binding before consent, concurrent-kill report synchronization, completion-based playback-audio throttling, seek-safe audio reuse, and an AppKit termination delegate that calls synchronous TX-off before async workspace shutdown.

### Authorized over-air tone validation

The OTA script requires `--run`, performs one burst only, and never retries or raises power automatically. The default conservative cable-only policy is unchanged; `DuplexPolicy.authorizedLab` permits explicit over-air consent with zero declared external attenuation while limiting attenuation to −30 dB or more, peak to −20 dBFS, and duration to 0.25 s.

| Run | Settings | Result |
|---|---|---|
| `ota-1500100000-20261215T134954Z` | −40 dB, −20 dBFS, 100 ms, RTL 25 dB | External RTL peak +4.41 dB at 1.500095 GHz; below the 10 dB external threshold. TX-off verified. |
| `ota-1500100000-20261215T135126Z` | −30 dB, −20 dBFS, 100 ms, RTL 40 dB | Inconclusive external baseline: 11.68 dB spread. TX-off verified. |
| `ota-1500100000-20261215T135211Z` | −30 dB, −20 dBFS, 100 ms, RTL 25 dB | External RTL peak +2.32 dB; below threshold. TX-off verified. |
| `ota-1500100000-20261215T135607Z` | −30 dB, −20 dBFS, 100 ms, RTL 25 dB, Pluto RX self-monitor | TX chain verified: **+20.94 dB at 1.500100864 GHz**. External RTL remained below threshold; OTA inconclusive. |
| `ota-1500100000-20261215T140449Z` | −30 dB, −20 dBFS, 250 ms, RTL 32.8 dB, Pluto RX self-monitor | TX chain verified: **+23.13 dB at 1.500100864 GHz**. External RTL peak +3.32 dB; OTA inconclusive. |

The test Mac holds `reassessment.json`, the original `result.json` and `trigger.log` under `dist/validation/ota-1500100000-20261215T140449Z/`. The script reported `tx_off_verified=true`. Post-test readback showed `hardwaregain=-89.75 dB`, `rf_port_select=A` and DDS `raw=0` on all four channels. Post-burst external target/guard excess was 1.93/2.32 dB. The validator now requires external RTL detection for an OTA pass. Pluto self-monitor readings serve as separate TX-chain evidence.

The December 15 round omitted audible speaker checks, a long-duration hardware soak and hosted CI. GPLv3 open-source distribution uses ad-hoc signing and does not require a Developer ID Application identity.

## Receiver DSP and analysis expansion · 2026-12-15

The SDRSharp/Gqrx benchmark is recorded in [receiver-benchmark.md](receiver-benchmark.md). This round adds signal statistics, audio DSP, I/Q correction, and configurable spectrum analysis with native controls.

| Command | Result |
|---|---|
| `swift build` | Passed with the integrated App/Core changes. |
| `swift run ChromaSDRTests` | **353/353 passed** in debug after the receiver-gap/UI round. |
| `swift run -c release ChromaSDRTests` | **353/353 passed** in release. |
| Focused signal statistics | 13/13 passed in isolated debug and release builds. |
| Focused audio DSP | 13/13 passed, including 10 new cases. |
| Focused IQ correction | 12/12 passed in debug and release. |
| Focused spectrum controls | 8/8 passed; broader spectrum filter 17/17. |
| Focused DSP routing/generation | 3/3 passed for raw-versus-corrected routing and stale-generation rejection. |
| Simulator GUI launch | Process started and remained running without crash output; assistive-access click-through was unavailable. |
| `scripts/build-app.sh` | Release bundle built with the new controls and metrics. |
| `codesign --verify --deep --strict --verbose=2 dist/ChromaSDR.app` | Valid on disk; satisfies its designated requirement. |
| Packaged app screenshot | `dist/ChromaSDR-receiver-dsp.png` captured after launch. |
| `swift run ChromaSDRProbe --parallel --seconds 3 --frames 4` | RTL 131,072 samples and Pluto 65,536 samples; zero observed queue gaps on both. |
| `git diff --check` | Passed before final review. |

Defaults preserve prior behavior: audio DSP and IQ correction are passthrough, and the spectrum analyzer keeps Hann with EMA alpha 1/8. Raw I/Q capture remains upstream of correction. No audible calibration, real-world impairment capture, or automated UI click-through was performed.

## Audio output, WAV playback, and ecosystem audit · 2026-12-16

The eight-application source audit is recorded in [sdr-ecosystem-audit.md](sdr-ecosystem-audit.md). It covers SDRSharp, Gqrx, SDR++, SDRangel, CubicSDR, welle.io, Quisk, and OpenWebRX+.

| Command | Result |
|---|---|
| `swift run ChromaSDRTests` | **353/353 passed** in debug. |
| `swift run -c release ChromaSDRTests` | **353/353 passed** in release. |
| `scripts/audio-probe.sh --run` | Direct 1 kHz tone passed through hardware AVAudioEngine output: 48,000 submitted/completed, 0 pending/dropped. |
| `scripts/audio-probe.sh --receiver simulator --run` | Receive→demod→output passed: 118 IQ buffers, 48,333 audio frames, zero IQ/audio drops, peak −4.09 dBFS. |
| `scripts/audio-probe.sh --receiver rtlsdr --frequency 100000000 --run` | Release live RTL path passed: 63 IQ buffers, 48,385 audio frames, zero IQ/audio drops, limiter peak 1.0. |
| `scripts/audio-probe.sh --receiver rtlsdr --frequency 100849500 --run` | Release live RTL path passed with zero IQ/audio drops and bounded PCM; target carrier remained weak. |
| Focused WAV playback | 13/13 passed, including PCM16/24/32, Float32, stereo downmix, 8 kHz upconversion, seek, stale-read cancellation, EOF drain/timeout, and offline rendering. |
| Focused SAM | 9/9 passed for phase/frequency lock, fading, fallback, DC rejection, continuity, reset, and squelch. |
| Focused audio limiter | 5/5 passed for bounded output, transparency, soft knee, all modes, and chunk continuity. |
| Focused audio device/output | Device 8/8; shared output 18/18; live probe remains green. |
| `scripts/build-app.sh` and strict codesign verification | Release bundle built and valid; `dist/ChromaSDR-audio-final.png` captured after launch. |

The direct-tone WAV is PCM16 mono 48 kHz, 1.0 s, RMS −23.0102 dBFS, peak −19.9995 dBFS, measured 1,000 Hz. Simulator and live RTL probes wrote valid PCM16 WAV artifacts. Live RTL runs validate routing, continuity, limiting, and completion; the tuned carriers were weak, so they do not establish clean known-carrier audio quality. Acoustic SPL, alternate-device hot-switching, and sustained speaker monitoring were not measured.

## Receiver gap and UI round · 2026-12-16

| Command | Result |
|---|---|
| `swift run ChromaSDRTests` | **353/353 passed** in debug. |
| `swift run -c release ChromaSDRTests` | **353/353 passed** in release. |
| NFM focused suite | 14/14 passed for CTCSS/DCS, deviation, de-emphasis, gating, reset, and legacy identity. |
| SpyServer focused suite | 12/12 passed for handshake, codecs, decimation, reconnect, cancellation, and pong-barrier retune ordering. |
| Interchange focused suite | 8/8 passed for SigMF datatypes, WAV-IQ fidelity, malformed/truncated data, and bounded playback. |
| Frequency Manager focused suite | 8/8 passed for migration, grouping, import/export, replacement policy, and size-bounded imports. |
| Spectrum focused suite | 25/25 passed, including 8 interaction cases; Metal shaders compile at runtime. |
| WAV/playback focused suite | 14/14 passed, including delayed EOF drain and timeout behavior. |
| `scripts/build-app.sh` and strict codesign verification | Release bundle built and valid. |
| Packaged app launch | Process stayed running; final screenshot captured at `dist/ChromaSDR-final-round.png`. |

UI audit repairs include a resizable native window with a 960×640 minimum, a prominent VIDEO DECODE/Robot 36 control, inline receiver errors, responsive capture toolbar, connected-remote configuration locking, bookmark gain recall with blank squelch, correct spectrum/waterfall regions and trace geometry, and I/Q playback EOF draining. AppKit inspection reported `resizable=true`; OCR confirmed the VIDEO DECODE tile. Assistive-access click-through remained unavailable.

This round used loopback SpyServer mocks and local I/Q fixtures. The [subsequent interchange tests](interchange-validation.md) read and wrote files with the SigMF reference library and libsndfile. Spectrum interaction and sheet checks in this round covered the source, shaders and build.

## Control API, AX.25, motion clips, and release automation · 2026-12-16

| Command | Result |
|---|---|
| `swift run ChromaSDRTests` | **722/722 passed** in debug. |
| `swift run -c release ChromaSDRTests` | **722/722 passed** in release. |
| Control API focused suite | 12/12 passed, including real loopback listener, auth, parser/body limits, validation/routing, connection bound, timeout, and restart invalidation. |
| Control API client focused suite | 8/8 passed for request construction, token redaction, endpoint validation, cancellation, real client/server loopback, oversized Content-Length, and oversized streamed bodies. |
| AX.25 focused filter | 19/19 passed, including AFSK/NRZI/HDLC/CRC, drift, noise, abort recovery, chunk invariance, adapter, reset, and integration. |
| Decoder registry focused suite | 11/11 passed for routing, bounds, cancellation, stale output, progress, failures, serialized reset ordering, coalescing, and max-concurrency 1. |
| Motion clip focused suite | 15/15 debug and release for detection, hysteresis, cooldown, pre/post-roll, gaps/retunes, bounds, and exhaustion. |
| Decoder/motion integration | 10/10 passed for selected-slice routing, cancel/stale output, packet bounds, motion clip routing, reset, squelch continuity, superseded-input continuity, disarm-during-recording, repeated-gap single-worker behavior, and repeated configuration-reset single-worker behavior. |
| `scripts/audio-probe.sh --udp-loopback` | Passed mono and stereo through the real Network.framework sender to a POSIX loopback receiver; exact packet sizes/bytes/tones/layout, zero drops/errors. |
| `scripts/audio-probe.sh --receiver rtlsdr --frequency 100000000 --run` | Passed live RTL-SDR receive→FM demod→audio/WAV: 2,064,384 IQ samples, 1.008 s, zero reported audio drops. |
| Final app bundle | Built, ad hoc signed/verified, and launched; CoreGraphics reported a 1280×2012 ChromaSDR window. Assistive-access click-through remained unavailable. |
| `bash -n scripts/notarize.sh` and `--help` | Passed; missing/partial/mixed credentials and identity mismatch fail closed. |
| Mocked notarization flows | Apple ID and API-key paths passed signing, submission, stapling, Gatekeeper, ZIP verification, and temporary-key cleanup. |

UDP loopback sent 12,000 mono frames in 24 packets and 12,000 stereo frames in 47 packets, with zero pending/dropped/invalid/failed/error counters. Mono 1 kHz measured 0.1000011; stereo L/R measured 0.1000011/0.0800010 with −124.48 dBFS crosstalk. Three consecutive runs were identical.

The December 16 control API, AX.25 and motion checks used loopback or deterministic fixtures. Later tests verified [AX.25/APRS decoding](ax25-validation.md) on recorded traffic audio and [motion clips](motion-validation.md) on recorded radar scenes with optical references. Live packet RF and local motion remain unmeasured.

The December 16 checks covered local GPLv3 release automation. They did not exercise a third-party control client or publish a GitHub release. Developer ID and notarization remain optional. The connected RTL-SDR is a generic RTL2832U, so the Blog-only bias tee is unavailable on this hardware.

`ChromaSDRControlCLI` was exercised as an external process against a loopback HTTP harness for all eight commands. Help, missing-token, invalid-usage, connection-failure, token-file boundary, regular-file/FIFO rejection, and JSON stdout/stderr behavior passed. Token files are limited to regular files of at most 4 KiB; client response bodies are bounded before JSON decoding.

## Structured APRS parsing and UI · 2026-12-16

| Command | Result |
|---|---|
| `CHROMASDR_TEST_FILTER=APRS swift run ChromaSDRTests` | 64/64 passed, including Mic-E DTI/ambiguity/symbol/telemetry/altitude, object/item/weather parser, and UI cases. |
| `swift run ChromaSDRTests` | 722/722 passed in debug. |

Fixtures cover uncompressed/compressed positions, coordinate bounds, timestamps, symbols, course/speed, altitude, messages/acks, status, live/dead objects and items, positioned/raw weather, wind/gust/temperature/rain/snow/humidity, Mic-E destination/SSID decoding, message codes, hemispheres, longitude offset, ambiguity, unknown payloads, malformed reports, and non-APRS frames. The packet UI shows structured details and badges all structured APRS report types instead of relying on the legacy position-only `isAPRS` flag. No on-air APRS capture was validated.

## POCSAG decoder and receiver integration · 2026-12-16

| Command | Result |
|---|---|
| `CHROMASDR_TEST_FILTER=POCSAG swift run ChromaSDRTests` | 32/32 passed: 24 core cases and 8 receiver/registry integration cases. |
| `CHROMASDR_TEST_FILTER='POCSAG integration' swift run ChromaSDRTests` | 8/8 passed for routing, selected audio, baud configuration, cancel/stale output, bounds, squelch gaps, and decoder-specific supersession. |
| `swift run ChromaSDRTests` | 722/722 passed in debug. |
| `swift run -c release ChromaSDRTests` | 722/722 passed in release. |

POCSAG fixtures cover 512/1200/2400 baud, tone offsets, noise, clock drift, custom/swapped tone pairs, preamble/sync, BCH/31,21 and parity, address/function boundaries, numeric/alphanumeric assembly, truncation, idle handling, chunk invariance, bit statistics, and impractical tone-pair rejection. One intermediate full-debug run hit a pre-existing SpyServer timing flake; the isolated test and full retry passed. No on-air POCSAG capture was validated.

## Morse decoder and receiver integration · 2026-12-16

| Command | Result |
|---|---|
| `CHROMASDR_TEST_FILTER=Morse swift run ChromaSDRTests` | 24/24 passed: 16 core cases and 8 receiver/registry integration cases. |
| `swift run ChromaSDRTests` | 722/722 passed in debug. |
| `swift run -c release ChromaSDRTests` | 722/722 passed in release. |

Morse fixtures cover common characters/punctuation, 5–40 WPM, 600/720/800 Hz tones, ±1.5% clock drift, Farnsworth spacing, noise/wrong tones/DC, one-sample chunks, stereo, finish/reset, invalid configuration, bounded text, selected AM/VFO audio, squelch gaps, and AX.25/POCSAG coexistence. Isolated dashes and ambiguous no-gap marks have explicit regressions. No on-air Morse capture was validated.

## Control API readback and live spectra · 2026-12-17

| Command | Result |
|---|---|
| `swift build` and `swift build -c release` | Passed with the existing linker search-path warnings. |
| `swift run ChromaSDRTests` and `swift run -c release ChromaSDRTests` | 745/745 passed in debug and release with default settings. |
| `CHROMASDR_TEST_FILTER='control API status' swift run ChromaSDRTests` | 4/4 passed, including earlier v1 JSON, a 65,536-bin input, invalid driver fields and unusable spectra. |
| `CHROMASDR_TEST_FILTER='control API' .build/debug/ChromaSDRTests` | 42/42 passed on three consecutive runs. |
| `CHROMASDR_TEST_FILTER='control API telemetry' swift run ChromaSDRTests` | 4/4 passed. Running `.build/debug/ChromaSDRTests` with the same filter across four workers for three rounds passed all 48 cases. |
| `CHROMASDR_TEST_FILTER='control API telemetry' .build/release/ChromaSDRTests` | 4/4 passed in release. |
| `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='control API' .build/debug/ChromaSDRTests` | 43/43 passed, including the offscreen native sheet, live simulator, stop/restart, scan and pane-switch cases. |
| `CHROMASDR_CONTROL_HARDWARE=both CHROMASDR_TEST_FILTER='control API hardware' swift run -c release ChromaSDRTests` | 3/3 passed with physical RTL-SDR and Pluto receivers, individually and in two concurrent panes. |
| `CHROMASDR_CONTROL_HARDWARE="$radio" CHROMASDR_TEST_FILTER='control API hardware' .build/release/ChromaSDRTests` | Passed all 32 physical test executions in the [trim checks](#lo-trim-and-device-rounding), including relaunch with unchanged defaults. |

The simulator exposed a failure path during testing. With +10 ppm LO trim, a 6 GHz dial request exceeded the device limit after correction. The receiver rejected the command but lost its readback. The session now queries the adapter after a failed update too. The regression test verified the prior 100,001,000 Hz LO, a fresh spectrum and then a successful retune to 101 MHz.

The external CLI sent authenticated commands to the app workspace. The tests compared the dial and selected VFO with adapter readback and checked the spectrum's center, rate and peak. After each command, two matching status responses had to show an increasing complex sample count. The final column shows the two counts observed immediately after the rate change.

| Receiver | LO readback | Requested sample rate | Sample rate readback | Samples after rate change |
|---|---|---|---|---|
| RTL-SDR | 100 → 101 MHz | 2,048,000 → 1,024,000 Hz | 2,048,000 → 1,024,000 Hz | 1,081,344 → 1,146,880 |
| Pluto | 2.400 → 2.401 GHz | 2,097,152 → 3,072,000 Hz | 2,097,152 → 3,071,999 Hz | 1,179,648 → 1,343,488 |

The Pluto returned a sample rate 1 Hz below the requested 3.072 MS/s. The spectrum kept the requested grid. On each receiver, a +50 kHz VFO change left the LO and spectrum grid unchanged. A 123 Hz sample-rate request failed validation and samples kept arriving. Stopping the receiver cleared both `readback` and `spectrum`.

With both radios running, the CLI retuned pane 2 (Pluto) from 2.4 GHz to 915 MHz. Pane 1 (RTL-SDR) stayed at 100 MHz and advanced from 688,128 samples before the retune to 1,605,632 afterward. These short tuning checks establish adapter readback and stream activity. They do not measure oscillator accuracy or sustained loss.

### LO trim and device rounding

For 100 and 101 MHz dial settings, the RTL-SDR reported exactly 100,001,000 and 101,001,010 Hz with +10 ppm trim, and 99,999,000 and 100,998,990 Hz with −10 ppm trim. The first two-radio test with +10 ppm failed its exact LO check on Pluto. A 2.4 GHz dial programmed 2,400,024,000 Hz and the adapter reported 2,400,023,998 Hz.

Two rounds of `.build/release/ChromaSDRProbe --device pluto --frequency "$targetHz" --rate "$rateHz" --frames 4` reproduced these values. Each probe used the programmed LO as `targetHz` and 2,097,152 Hz as `rateHz`. Both 2.401 GHz cases also ran at 3,072,000 Hz and returned the same LO with a 3,071,999 Hz rate.

| Dial | Programmed LO at +10 ppm → readback (Hz) | Programmed LO at −10 ppm → readback (Hz) |
|---|---|---|
| 915 MHz | 915,009,150 → 915,009,148 | 914,990,850 → 914,990,850 |
| 2.400 GHz | 2,400,024,000 → 2,400,023,998 | 2,399,976,000 → 2,399,976,000 |
| 2.401 GHz | 2,401,024,010 → 2,401,024,008 | 2,400,975,990 → 2,400,975,988 |

The physical test allows ±2 Hz for Pluto LO and ±1 Hz for Pluto sample rate. RTL-SDR checks remain exact. Both devices must report exactly the same LO before and after a VFO-only change or a rejected rate. The API returns the values reported by each adapter.

The final matrix used the release test binary with `radio` set to `both`, `rtlsdr`, `pluto` and `both` in sequence. Each sequence passed 3/3, 1/1, 1/1 and 3/3. Four sequences covered the original defaults, +10 ppm, −10 ppm and the original defaults again. The last run confirmed that the process overrides left the saved settings unchanged.

For the two trimmed sequences, `rtlSerial` and `plutoSerial` held the local device serials. The command used `ppm=10` or `ppm=' -10'`. The leading space matters because the defaults parser treated bare `-10` as a separate key. That preliminary run used nominal frequencies and is excluded from the matrix.

```bash
CHROMASDR_CONTROL_HARDWARE="$radio" CHROMASDR_TEST_FILTER='control API hardware' \
  .build/release/ChromaSDRTests "-receiver.ppm.rtlSDR.$rtlSerial" "$ppm" \
  "-receiver.ppm.pluto.$plutoSerial" "$ppm"
```

## Packaged Control API sheet · 2026-12-17

`scripts/build-app.sh` built and ad hoc signed the app. Both `plutil -lint dist/ChromaSDR.app/Contents/Info.plist` and `codesign --verify --strict dist/ChromaSDR.app` passed.

`swiftc -typecheck -swift-version 6 scripts/control-ui-smoke.swift` passed. With existing macOS Accessibility permission, `swift scripts/control-ui-smoke.swift --run` passed three consecutive runs. Missing or extra arguments returned exit status 2. A missing app returned exit status 1.

The script opened Local Control API from the packaged app's toolbar. The listener started off with an editable port of 8765. Entering 65536 kept it off. Entering 0 and enabling it bound a loopback port and disabled the field. The token stayed masked. An unauthenticated `GET /v1/status` returned HTTP 401. Disabling the listener restored editing and the port refused connections. The check closed its own app instance.

## Simulator workspace and loopback control · 2026-12-17

| Command | Result |
|---|---|
| `swift build` and `swift build -c release` | Passed with the new SwiftUI launcher and existing linker search-path warnings. |
| `swift run ChromaSDRTests` | 737/737 passed in debug after the command priority fix. |
| `swift run -c release ChromaSDRTests` | 737/737 passed in release after the same fix. |
| `CHROMASDR_TEST_FILTER='control API' swift run ChromaSDRTests` | 34/34 passed, including eight workspace cases. |
| `CHROMASDR_TEST_FILTER='control API' swift run --scratch-path "$scratch" --jobs 2 ChromaSDRTests` | 34/34 passed with both executables located in a separate SwiftPM build directory. |
| `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='control API UI' swift run ChromaSDRTests` | 1/1 passed with the native sheet in an offscreen AppKit window. |
| `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='control API UI' swift run -c release ChromaSDRTests` | 1/1 passed in release. |
| `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='control API' .build/debug/ChromaSDRTests` | 35/35 passed with UI coverage enabled. |
| `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='control API UI' .build/debug/ChromaSDRTests` | Passed ten consecutive runs. |
| `CHROMASDR_TEST_FILTER='retains pending rate' .build/debug/ChromaSDRTests` | Stopping during a pending rate and frequency change passed ten consecutive runs. |
| `CHROMASDR_TEST_FILTER='control API' .build/debug/ChromaSDRTests` | 34/34 passed on five consecutive runs. |
| `CHROMASDR_TEST_FILTER='control API CLI drives live simulator DSP' .build/debug/ChromaSDRTests` | Eight concurrent processes, four runs each. 23/32 passed before the priority change and 32/32 afterward. |
| `CHROMASDR_TEST_FILTER=rigctl .build/debug/ChromaSDRTests` | 16/16 passed, including an explicit nonzero port and an occupied-port error. |
| `scripts/build-app.sh` | Built and ad hoc signed the release bundle. |
| `plutil -lint dist/ChromaSDR.app/Contents/Info.plist` and `codesign --verify --strict dist/ChromaSDR.app` | Both passed. |

The Control API and rigctl listeners now specify the port once in the loopback endpoint. The former duplicate specification caused fixed-port binds to fail even when the requested port was free. The tests distinguish a successful bind from an occupied port and verify that the first server remains reachable.

The tests start the app’s workspace with hardware discovery disabled and temporary storage. An authenticated POST from macOS curl tuned the simulator to 101.25 MHz. The external CLI read back the same state. CLI tests cover all nine commands, stale credentials, invalid requests, two-pane isolation and independent VFO tuning. The adapter tests cover cancellation, stopping during a pending retune and a recording finalized while a stop command waits. A scripted tune and rate change also appeared in idle status.

In a separate temporary build directory (`$scratch`), SwiftPM built both executables but supplied a relative process name for the runner. The test now locates the CLI beside `Bundle.main.executableURL`. After this test-only path change, the focused debug run passed in both build directories and the full release suite passed again.

During reception, the spectrum followed a CLI change to 1.024 MS/s and 101 MHz. Stopping a recording produced a readable 48 kHz WAV containing nonzero samples. In a separate two-slice run at 240 kS/s, changing the selected VFO to 99.95 MHz finalized the WAV before the CLI received its response. The receiver center stayed at 100 MHz and the other slice at 100.03 MHz.

An initial full debug run passed 736/737 when the live simulator test failed at `rate 1024000`. Repeating that test under load produced nine `request_timeout` errors, seven on rate changes and one each on tuning and mode changes. The server now dispatches commands at the same `.userInitiated` priority as receiver processing. All 32 attempts passed at the same load with the original 2.048 MS/s starting rate and five-second request timeout.

The opt-in sheet test used `NSTextView.insertText` to edit the port and `NSSwitch.performClick` to toggle the listener. The initial field showed 8765. Entering 65536 kept the listener off with an editable field and an error. Entering 0 then switching on bound a loopback port and disabled the field. Switching off cleared the token and restored editing. A separate offscreen check in light and dark appearances confirmed the inline error, status URL and masked token. These checks used no external accessibility automation or physical radio.

## DTMF decoder and receiver integration · 2026-12-17

| Command | Result |
|---|---|
| `CHROMASDR_TEST_FILTER=DTMF swift run ChromaSDRTests` | 25/25 passed: 16 core cases and 9 receiver/registry integration cases. |
| `swift run ChromaSDRTests` | 722/722 passed in debug. |
| `swift run -c release ChromaSDRTests` | 722/722 passed in release. |

DTMF fixtures cover all sixteen symbols and A–D, silence/noise/single-tone/off-frequency rejection, forward/reverse twist, ±1.5% timing drift, one-sample and uneven chunks, stereo downmix, finish/reset, invalid configuration/audio, bounded sequences, minimum durations, repeat suppression, energy thresholds, progress, selected AM/VFO audio, squelch gaps, configuration resets, and AX.25/POCSAG/Morse coexistence. No on-air DTMF capture was validated.

## Loopback receive-only rigctl · 2026-12-16

| Command | Result |
|---|---|
| `CHROMASDR_TEST_FILTER=rigctl swift run ChromaSDRTests` | 15/15 passed. |
| `swift run ChromaSDRTests` | 722/722 passed in debug. |
| `swift run -c release ChromaSDRTests` | 722/722 passed in release. |

Rigctl binds only to 127.0.0.1, defaults off, and exposes frequency/mode/VFO/squelch get/set plus info/dump-state. TX/PTT commands are rejected, unsupported passbands return `RPRT -11`, SAM and AMS remain distinct, and timed-out/stopped connections cancel in-flight commands. Tests cover parser fragmentation/limits, real loopback get/set, multiple clients, malformed/overlong lines, TX rejection, capacity, idle timeout, port conflict, stop/restart, and cancellation. At the time, the test target could not import ChromaSDRApp, so the app adapter received compile and source review. No external rigctl client or GUI click-through was validated.

## Configurable audio output rate · 2026-12-16

| Command | Result |
|---|---|
| `CHROMASDR_TEST_FILTER=audio swift run ChromaSDRTests` | 117/117 passed, including all output-rate and receiver integration cases. |
| `CHROMASDR_TEST_FILTER='audio output rate' swift run ChromaSDRTests` | 5/5 passed for default/supported rates, renderer rate/resampling, flush/stale completions, invalid-rate preservation, and 48 kHz WAV. |
| `swift run ChromaSDRTests` | 722/722 passed in debug. |
| `swift run -c release ChromaSDRTests` | 722/722 passed in release. |

Output supports 44.1/48/96 kHz mono/stereo. The 48 kHz demod/WAV path is unchanged; non-48 kHz output uses bounded linear resampling with rate/layout reset and output-rate frame accounting. AVFoundation offline rendering uses a dedicated mixer to avoid an extra 44.1 kHz mono downmix while preserving player volume. Physical output-device validation was not run.

## Opt-in audio noise reduction · 2026-12-16

| Command | Result |
|---|---|
| `CHROMASDR_TEST_FILTER='audio noise reduction' swift run ChromaSDRTests` | 12/12 passed. |
| `swift run ChromaSDRTests` | 722/722 passed in debug. |
| `swift run -c release ChromaSDRTests` | 722/722 passed in release. |

The stage uses a 512-sample Accelerate FFT with 256-sample overlap-add, independent per-channel state, lower-quarter spectral noise estimation, symmetric adaptation, and bounded over-subtraction. Default configuration remains exact bypass; enabled processing runs before filters and AGC with a fixed 512-sample (10.67 ms) latency. Deterministic fixtures cover noise attenuation, tone preservation, SNR improvement, stereo isolation, chunk invariance, reset/layout changes, validation, latency bounds, ordering, and noise-floor bypass. Physical listening validation was not run.

## Live RTL-SDR WFM stereo/RDS survey · 2026-12-16

These pilot counts describe the December 16 detector. See the [December 17 field survey](wfm-stereo-rds-design.md#local-field-survey) for the later coherence check and independent RDS analysis.

| Command | Result |
|---|---|
| `scripts/audio-probe.sh --receiver rtlsdr --receiver-mode wfm --frequency 100369000 --seconds 10 --run` | Audio path passed; stereo pilot present 625/625 buffers, locked 622/625; 480,001 stereo frames, zero IQ/audio drops. RDS sync observed but no valid groups/metadata. |
| `scripts/audio-probe.sh --receiver rtlsdr --receiver-mode wfm --frequency 103717500 --seconds 10 --run` | Audio path passed; stereo pilot present 625/625, locked 622/625; 480,001 stereo frames, zero drops. RDS sync observed but no valid groups/metadata. |
| `scripts/audio-probe.sh --receiver rtlsdr --receiver-mode wfm --frequency 103717500 --seconds 30 --run` | Audio path passed; pilot present 1,875/1,875, locked 1,872/1,875; 1,440,001 stereo frames, zero drops. Final RDS unsynchronized, 27 valid blocks, 0 groups. |
| `scripts/audio-probe.sh --receiver rtlsdr --receiver-mode wfm --frequency 106717500 --seconds 20 --run` | Audio path passed; pilot present 1,250/1,250, locked 1,247/1,250; 960,001 stereo frames, zero drops. RDS sync observed but no valid groups/metadata. |
| `scripts/audio-probe.sh --receiver rtlsdr --receiver-mode wfm --frequency 103717500 --seconds 20 --run --iq-output dist/rtl-wfm-103717500` | Captured 40,960,000 complex frames (20 s, 327,680,000 bytes) with zero gaps/drops; SHA-256 `9edba72a4f6077b1bf3424df1e874273d400945a6c4b6df4ea88436e71d78ace`. |
| SIGINT/SIGTERM during a 30 s simulator IQ capture | Both signals stopped after about 3 s, emitted interrupted JSON, finalized nonzero `.iq` + JSON with valid SHA-256, and left no `.partial` files. |

The live survey confirms real RTL-SDR WFM demodulation, stereo layout, 19 kHz pilot recovery, and stable audio scheduling at three carriers. It does **not** confirm RDS metadata decoding: synchronization was observed intermittently, but no capture produced a complete valid group, PI, PS, or RT. The saved 103.7175 MHz IQ capture replays deterministically to the same RDS counters. A five-second offline search across 56.5–57.5 kHz in 100 Hz steps also produced zero complete groups at every candidate, so the survey provides no evidence of a decodable RDS carrier at the tested frequencies.

Probe status now distinguishes `rds_groups_decoded`, `rds_sync_observed`, `pilot_observed`, and `not_observed`; sync-only observations are not reported as decoded RDS.

## Live RTL-SDR two-slice VFO stress · 2026-12-16

| Command | Result |
|---|---|
| `swift run -c release ChromaSDRStress --device rtlsdr --frequency 103717500 --rate 2048000 --slices 2 --seconds 3 --cycles 1 --record-dir <tmp>` | Passed: 189 frames / 6,193,152 complex samples, both slices 189/189, zero IQ discontinuities/drops, one recording finalized and playback/SHA-256 verified. |
| Bank timing from the same run | p50 6.6205 ms, p95 8.56025 ms, p99 10.369042 ms, max 15.33525 ms. |
| Slice state | WFM slice locked with pilot present; NFM slice squelch open. |
| Debug-build live run | Did not meet throughput: 28 frames in 3 s, 7 discontinuities, 4,227,072 dropped samples, bank p50 349.6 ms; watchdog cancelled the run. Release is the meaningful live configuration. |
| `scripts/stress.sh --device RTLSDR --frequency 103717500 --rate 2048000 --slices 2 --seconds 1 --cycles 1 --record-dir <tmp>` | Passed: 63 frames / 2,064,384 samples, both slices 63/63, zero gaps/drops, one recording finalized and playback/SHA-256 verified; bank p99 20.656 ms. |
| `swift run -c release ChromaSDRStress --device rtlsdr --frequency 103717500 --rate 2048000 --slices 2 --seconds 20 --cycles 3 --timeout 90` | Passed 3 live restart cycles: 3,931 frames / 128,811,008 complex samples, zero gaps/drops, both slices 3,931/3,931; bank p99 8.981 ms, max 26.520 ms; wall time 63.95 s. |

The live run used the actual RTL-SDR indexed stream through one FFT and one `VFODemodulatorBank`. It validates real two-slice fan-out, timing, continuity, and recording in the optimized build; it does not replace a longer RF soak.

Stress arguments now reject durations above 3,600 seconds before `Duration` construction and reject fractional RTL-SDR sample rates. The shell wrapper normalizes device case and selects the release build for live RTL-SDR runs.

The three-cycle soak reused one physical RTL-SDR across repeated start/stop cycles. It validates sustained optimized two-slice processing and restart behavior for approximately one minute; it is not a multi-hour soak and does not measure ADC/driver loss.

## WFM stereo, RDS, multi-slice, and audio networking · 2026-12-16

| Command | Result |
|---|---|
| `swift run ChromaSDRTests` | **461/461 passed** in debug. |
| WFM stereo focused suite | 15/15 passed, including 96k/192k/2.048M/2.097152M end-to-end fixtures. |
| `scripts/audio-probe.sh --wfm-stereo` and `--wfm-stereo --run` | Passed: pilot locked, blend 0.9999428, L/R −19.27/−26.64 dBFS, crosstalk −93.09/−85.71 dBFS, 24,000 frames completed, zero drops. |
| RDS focused suite | 33/33 passed, including standards-based 0A/0B vectors, PI/PS/RT/PTY/TA/TP/MS, filtered complex acquisition, reset/gap/squelch, and processor publication. |
| VFO focused suite | 12/12 passed for offset tuning, independent slice state, selection stability, gaps, SSB/SAM, and nil-path identity. |
| Receiver processor focused suite | 7/7 passed for selected-slice routing, WAV finalization/flush, nonselected retune, raw silence, legacy sidecar, and one-slice compatibility. |
| `.build/release/ChromaSDRStress --seconds 0.25 --slices 2 --rate 2048000 --fft-size 2048 --cycles 1 --timeout 10` | Passed: 192 frames, 393,216 IQ samples, zero gaps/drops; bank p99 0.363 ms, max 15.159 ms including startup. |
| UDP audio focused suite | 14/14 passed for S16LE endianness, 1024-byte packets, stereo layout, bounds, drops, lifecycle, and failures. |
| DSB focused suite | 9/9 passed for coherent recovery, phase/polarity, DC rejection, continuity, reset, and metadata. |
| Bias tee focused suite | 5/5 passed for default-off, model gating, unsupported/missing symbol, failed writes, and force-off-before-close. |
| Audio network integration | 3/3 passed for selected-slice UDP routing, WFM→AM→RAW layout/disable, and destination validation. |
| Final app bundle | Built, ad hoc signed/verified, launched; CoreGraphics reported a 1152×1812 ChromaSDR window. Assistive-access click-through remained unavailable. |

The WFM probe wrote a 96,044-byte interleaved stereo PCM16 WAV at 48 kHz with 24,000 frames. RDS and stereo were decoded together from synthetic 96/192/384 kHz IQ. On December 16 the 2.048 MS/s RDS test covered indexing and stress only. See the [WFM and RDS evidence](wfm-stereo-rds-design.md) for later high-rate and real broadcast checks. UDP used deterministic sender injection. Bias tee was not enabled on physical hardware.

## Receiver audit and integration · 2026-12-15

| Command | Result |
|---|---|
| `swift build` and `swift run ChromaSDRTests` | Baseline passed 106/106. Final run via `scripts/verify.sh` passed 126/126. The script also reported the uncommitted work. |
| `swift build -c release` | Passed with the normal release flags after removing the test-only import requirement. |
| `swift run -c release ChromaSDRTests` | Passed 126/126. |
| `scripts/build-app.sh` | Built and ad hoc signed dist/ChromaSDR.app. |
| `plutil -lint dist/ChromaSDR.app/Contents/Info.plist` | OK |
| `codesign --verify --deep --strict --verbose=2 dist/ChromaSDR.app` | Valid on disk. Satisfies its designated requirement. |
| `swift run ChromaSDRProbe --list` | Found the simulator and both USB devices listed above. |
| `swift run ChromaSDRProbe --device simulator --frequency 100000000 --rate 2048000` | 8 buffers, 16,384 samples, peak 99.625500 MHz at −7.80 dBFS, zero observed gaps. |
| `swift run ChromaSDRProbe --parallel --seconds 3 --frames 8` | 8 buffers each. RTL received 262,144 samples and Pluto received 131,072. Zero software queue gaps on both. |
| `git diff --check` | Passed. |

Readback in the parallel run showed 100 MHz, 2.048 MS/s and 25.4 dB for RTL with bandwidth unavailable. Pluto reported 2.4 GHz, 2.097152 MS/s, 35 dB and 2.097152 MHz bandwidth. The frame cap ends this test early. It measures a short capture, with no claim of sustained lossless reception. The Command Line Tools linker emitted nonfatal missing search-path warnings.

### Packaged GUI checks

Launched successive local builds with `open dist/ChromaSDR.app` and used the macOS accessibility interface.

- Started and stopped the simulator. Entered 101500000, saw 101.500 MHz and saved a sensing reference. Scan Band returned to 101.5 MHz with 13 results. Show All allowed selection of 100.6135 MHz.
- Observed repeated decoder resets under UI load before separating display updates. A subsequent run reached 47,532,032 simulator samples with zero queue gaps while Robot 36 was searching.
- Armed a peak trigger and saved 512,000 complex samples in 0.250 s. Recorded a muted WAV with 203,281 frames. `afinfo` confirmed mono 48 kHz 16-bit PCM. These early GUI examples are under local dist/Examples and predate the digest and extended I/Q provenance.
- Opened the clip via ⌘O. The player reached EOF, displayed a 99.6255 MHz peak at −7.8 dBFS and could play again. Ran the bundled Python inspection example and observed peak bin 649.
- Started an RTL pane alongside the simulator. Both showed independent peaks and running controls. Closed the RTL pane and verified the simulator continued until stopped.

The December 15 GUI checks preceded the final metadata, audio rounding and ad hoc signing edits. Those changes were checked by tests and package validation. That GUI round omitted audible speaker checks, long-duration load tests, RF transmission, real-world protocol decoding and hosted CI. GPLv3 open-source release artifacts use ad-hoc signing. Developer ID and notarization are optional.

### Decoder and persistence evidence

- Synthetic Robot 36 tests cover a complete complex FM color-bar transmission at 48 kHz with PNG pixel checks, plus three lines from split 2.048 MS/s I/Q. Live testing reached search mode only.
- Synthetic legacy 802.11a/g tests recover a known beacon across chunk boundaries at eight OFDM rates with carrier offset, exercise 30.72 MS/s input, and reject corrupt or discontinuous input. Generic OFDMA tests exercise disjoint allocations and overlap rejection.
- Capture tests cover same-size mutation, seek and gap boundaries, pre/post-roll, sidecar conflicts, WAV sample timing, signed spectrum differences and activity retention across devices.

## Earlier baseline verification at cb0a25f

- Simulator probe: 8 frames / 16,384 complex samples at 2.048 MS/s; peak at 99.625317 MHz, matching the deterministic simulator's −0.183 × span tone.
- RTL-SDR adapter smoke: read the device serial and captured 32,768-sample frames at 2.048 MS/s with 25 dB manual gain; retuned to 100.1 MHz; changed to 1.024 MS/s; stopped in 33 ms; restarted successfully.
- Pluto adapter smoke: captured 16,384-sample frames; changed sample rate from 2.097152 to 3.072 MS/s; stopped in 4 ms; restarted successfully.
- The legacy RTL-SDR library required `rtlsdr_reset_buffer` before reads and a `rtlsdr_set_tuner_gain` fallback; both are handled by the adapter.
- Independent `ChromaSDRProbe` validation discovered all three sources and captured live RTL-SDR at 2.048 MS/s and Pluto at both 3.072 and 30.72 MS/s.
- Parallel probe validation captured RTL-SDR and Pluto simultaneously (`--parallel`): 8 frames each, 262,144 RTL samples and 131,072 Pluto samples, with independent peaks.
- `scripts/verify.sh`: full debug build passed; the suite later grew to 106/106 tests: Core DSP 15, hardware 9, features 10, scripting 8, sensing 16, IQ playback 8, OFDM 14, duplex policy 13, SSTV 13.
- Python scripting loaded Homebrew Python 3.15.2 and passed eight focused tests, including concurrency, exception capture, context injection, and command round-trips.
- RF sensing passed sixteen deterministic energy, interference, and channel-occupancy tests.
- Generic OFDM passed fourteen framing, FFT, pilot equalization, common-phase, and BPSK/QPSK/16-QAM/64-QAM soft-demapping tests.
- Streaming IQ playback passed eight bounded-chunk, seek, rate, pause/cancel, EOF, and corruption tests.
- Robot 36 SSTV decoded a complete synthetic 320×240 frame, rejected bad VIS parity, resynchronized across a missing line, and remained chunk-invariant.
- Duplex policy passed thirteen state-machine, permit, safety-limit, expiry, and TX-off tests. The hardware transmit path had not yet been enabled at `cb0a25f`.
- `scripts/build-app.sh`: release build and local `.app` bundle succeeded.
- Packaged app launch: process stayed running, `Info.plist` validated, and a 2940×1912 smoke-test screenshot was captured. Accessibility automation was unavailable, so synthetic UI clicks were not tested.
- Final release bundle rebuilt from the committed sources and launched cleanly with the multi-device workspace and sensing panel.
