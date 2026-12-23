# ChromaSDR requirements audit · 2026-12-15

## What this repo does

ChromaSDR receives and analyzes radio signals on macOS. I assessed the requirements in AGENTS.md, CONTEXT.md and the handoff at `cb0a25f` for one or two local receivers, one speaker output and bounded recording analysis. The [validation log](validation.md) separates tests, short live checks and open questions.

This audit records the 126-test baseline at `cb0a25f`. See the [handoff](HANDOFF.md) for current capabilities, including [live audio and UDP](validation.md#live-audio-and-udp), [Duplex Lab transmissions](validation.md#duplex-lab-on-pluto), [two-hour reception](multi-device-design.md#sustained-reception) and [recorded broadcasts](wfm-stereo-rds-design.md#recorded-broadcast-results).

## Must fix

1. **Sample loss under UI load — fixed for the reproduced case** ([ReceiverSession.swift](../Sources/ChromaSDRApp/ReceiverSession.swift#L220)).
   - **Role** · The session delivers each radio buffer to processing and periodically updates the display.
   - **Problem** · Waiting for the main actor on each buffer let the small queue overflow during GUI use. The decoder repeatedly reset.
   - **Change** · Index samples before queueing, separate decoder work, and publish only the newest throttled display update. Handle clip completion separately.
   - **Impact** · A dropped display update no longer discards a completed clip. The simulator retest reached 47,532,032 processed samples with zero reported gaps. Sustained high-rate hardware loads still need measurement.
2. **Capture finalization and integrity — fixed** ([IQRecorder.swift](../Sources/ChromaSDRFeatures/IQRecorder.swift#L178), [IQPlaybackSource.swift](../Sources/ChromaSDRFeatures/IQPlayback/IQPlaybackSource.swift#L214)).
   - **Role** · The sidecar describes the raw sample file. Both are needed to interpret a recording.
   - **Problem** · Conflicting destinations could leave an inconsistent pair. A size check missed same-length file changes, and missing samples were invisible on replay.
   - **Change** · Reject sidecar collisions, retain recoverable raw data on finalization failure, roll back failed scripted moves, record sample gaps and check SHA-256 on full reads.
   - **Impact** · Existing metadata survives conflicts. The decoder resets at indexed gaps. Partial reads and old files have weaker integrity guarantees.
3. **Stale signals after tuning or scanning — fixed** ([SpectrumAnalyzer.swift](../Sources/ChromaSDRCore/DSP/SpectrumAnalyzer.swift#L53), [SignalDetector.swift](../Sources/ChromaSDRFeatures/SignalDetector.swift#L28)).
   - **Role** · The analyzer averages power over time. A scan combines many tuning steps.
   - **Problem** · Old bins leaked into a new tuning grid. Later scan steps replaced earlier detections.
   - **Change** · Reset averaging on grid changes, discard stale buffers and merge nearby detections by strongest power within the requested band. Join scan cleanup before reopening the device.
   - **Impact** · Early signals remain selectable. A simulator scan retained 13 results and restored the initial frequency.
4. **Robot 36 compatibility — fixed against fixtures** ([SSTVDecoder.swift](../Sources/ChromaSDRCore/DSP/SSTV/SSTVDecoder.swift), [SSTVMath.swift](../Sources/ChromaSDRCore/DSP/SSTV/SSTVMath.swift)).
   - **Role** · The VIS header identifies the image format.
   - **Problem** · The decoder and its generated input agreed on reversed bit conventions. Frame completion could require another sync after the last line.
   - **Change** · Correct tone polarity and bit order, reset stored color state, and complete line 240 without an extra sync. Test complex FM through exported PNG pixels.
   - **Impact** · A complete synthetic transmission now produces the expected colored image. Real recordings are still needed to assess weak-signal behavior.
5. **Release build and bundle validation — fixed locally** ([packaging script](../scripts/build-app.sh), [test runner](../Sources/ChromaSDRTests/Main.swift)).
   - **Role** · SwiftPM builds all executable targets, including tests. macOS verifies a signature over the completed bundle.
   - **Problem** · Test-only imports broke ordinary optimized builds. Copying a signed executable into a new bundle left an invalid resource seal.
   - **Change** · Use package access for the test helpers and sign the assembled app locally. Fail packaging if verification fails.
   - **Impact** · Plain release builds, optimized tests and strict bundle verification pass. GPLv3 open-source distribution uses ad-hoc signing and checksummed release artifacts; Developer ID/notarization is optional.

## Should fix

6. **Receiver controls and diagnostics — fixed within driver limits** ([ReceiverPane.swift](../Sources/ChromaSDRApp/ReceiverPane.swift#L401), [hardware adapters](../Sources/ChromaSDRHardware)).
   - **Role** · Operators tune in Hz or MHz and need to see the actual hardware settings.
   - **Problem** · Plain Hz entry could be interpreted as MHz. Requested gain could differ from a tuner's discrete setting.
   - **Change** · Parse long integer input as Hz, commit once, isolate fast display updates and query available readback. Keep LO trim with each device.
   - **Impact** · Entering 101500000 tuned to 101.5 MHz. The live RTL tuner reported 25.4 dB while its bandwidth remained unavailable.
7. **WAV timing and history comparisons — fixed** ([AudioRecorder.swift](../Sources/ChromaSDRFeatures/AudioRecorder.swift), [ActivityAtlas.swift](../Sources/ChromaSDRFeatures/ActivityAtlas.swift)).
   - **Role** · New recordings and saved traces should support repeatable comparisons.
   - **Problem** · Rounding silence independently for each buffer accumulates timing error. The largest positive bin difference can hide a larger decrease.
   - **Change** · Carry fractional samples between writes and select the largest absolute change while preserving its sign.
   - **Impact** · Regression tests cover short squelched buffers and a 25 dB fade alongside a smaller increase.

## Requirement coverage at the audit baseline

| Area | Result | Remaining boundary |
|---|---|---|
| Native receiver, tuning, demodulation, scan, bookmarks, two panes | Implemented and smoke tested | Audible output, sustained load, unplug and automated GUI regression |
| Sensing, interference estimates, history, clips, I/Q, WAV | Implemented with tests | Software counters cannot measure loss inside an ADC or driver |
| Playback and video | Visual player, Robot 36 live and offline, PNG export | Audio replay, real-signal characterization and motion video |
| OFDM and OFDMA | Offline legacy management frames and soft bits for known allocations | Automatic allocation recovery, full protocol stacks, LTE/NR and live protocol validation |
| [Python console](scripting.md) | Receiver commands and transmitter sequences run from the selected pane. Stop terminates the worker process and cancels the sequence. | Scripts have full local privileges. |
| Pluto duplex | Software permit and shutdown policy tested | Hardware TX, arming controls, separate review and attenuated loopback remain outstanding |
| Release engineering | Debug and release tests, GPLv3 open-source package/workflow configuration, ad hoc signing, checksums | Hosted CI and optional Developer ID/notarization |

**Verdict** · The receive workflows are usable locally. The full expansion request remains open. Prioritize real-signal and long-duration validation before claiming complete decoder or hardware support.

**Audit scope** · The December 15 review excluded transmission, external RF calibration, public distribution and exhaustive code-path coverage. The code graph had partial Swift coverage in five files. Direct source checks covered the reported ranges. See the [validation log](validation.md) for later measurements.
