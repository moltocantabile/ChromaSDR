# Feature Roadmap

## Implemented Baseline

- Native RTL-SDR and Pluto adapters, optional SoapySDR 0.8 RX, rtl_tcp and SpyServer. The simulator is confined to developer tools and tests.
- [Input and range reporting](hardware-setup.md) with automatic RTL tuner/direct sampling changes and per-port Pluto RX/TX coverage.
- Device discovery, diagnostics, start/stop, and configuration.
- [Live spectrum and waterfall](spectrum-interaction.md) with cursor power, one-time range fitting and click or Option-click tuning.
- FFT size/window, exponential averaging, and average/peak-hold/min-hold detector controls.
- Spectrum/waterfall pan, zoom, dB range, show/hide/clear, bookmark markers, [A/B measurements](spectrum-interaction.md#compare-two-frequencies) and reference overlay.
- FM, stereo WFM, AM, DSB, SAM, USB, LSB, and CW demodulation with squelch and audio output.
- Native RDS PI/PS/RT/PTY/TA/TP/MS decoding and status, verified on [recorded broadcasts](wfm-stereo-rds-design.md#recorded-broadcast-results) and an accelerated two-hour replay.
- [Receiver workspace](receiver-workspace.md) with collapsible settings, independent center and VFO validation, unit parsing and step controls.
- Bookmarks, signal detection, adaptive scanning, saved-group and preset channel scanning, and I/Q capture.
- [ADS-B aircraft, dual-channel AIS vessels and VHF airband](receiver-benchmark.md#specialized-receivers) with recorded traffic checks, offline plots and CSV.
- Applied-setting and stream-health diagnostics.
- Multiple panes with linked tuning, one speaker source and [paired Pluto RX and TX views](validation.md#three-pane-radio-test). RTL-SDR and Pluto passed [two hours of concurrent reception](validation.md) in each of FM and WFM with spectrum and audio processing and zero indexed drops.
- RF sensing panel with energy, interference, channel occupancy, and saved reference trace.
- Signal entropy, spectral flatness/crest, 99% occupied bandwidth, and noise-relative occupancy metrics.
- Audio high/low/notch filtering, software AGC, and I/Q impulse noise blanking.
- I/Q swap, inversion, amplitude/phase balance, and DC correction.
- NFM deviation/de-emphasis, CTCSS/DCS decoding, and tone/code squelch.
- Native embedded Python scripting console with [sample-counted I/Q recordings](receiver-workspace.md#record) verified on the simulator and both radios.
- [Recording library](recordings-browser.md) with frequency, mode and filename search. Streaming I/Q player with transport, spectrum and decoder selection.
- Robot 36 FM reception, progress, playback and PNG export. [Archived ISS and ARISSat-1 audio](sstv-validation.md) and synthetic drift, noise and fade tests verified.
- Legacy OFDM beacon and probe inspection with [pilot-based clock tracking](ofdm-channelization-design.md#sampling-clock-and-carrier-tracking) on compatible recordings.
- Generic OFDM and externally allocated OFDMA soft demapping. Hardware-free transmit and shutdown tests.
- Heuristic OFDMA allocation recovery and experimental allocation sensing in the UI.
- Remote rtl_tcp source dialog and workspace registration.
- SpyServer source with capability negotiation, decimation/format selection, and pong-barrier retunes.
- SigMF and stereo WAV-IQ capture/playback, including [SDRangel WAV import](interchange-validation.md#open-a-recording).
- Frequency Manager with groups, notes, tags, bandwidth metadata, search, and JSON import/export.
- I/Q-player audio replay with 0.5–4× time scaling, mode, volume, and status controls.
- Direct WAV playback with transport, seek, output-device selection, and format diagnostics.
- Bounded AVAudioEngine output, CoreAudio device routing/fallback, played-back completion telemetry, async WAV writing, and soft limiting.
- Gqrx-style S16LE UDP audio output and default-off RTL-SDR Blog bias tee.
- Two-slice VFO operation with one device owner and selected-slice audio/WAV/UDP routing.
- Localhost bearer-authenticated Control API and CLI with independent VFO tuning, device readback and live spectrum summaries.
- Per-pane [Hamlib control](receiver-workspace.md#hamlib-control) of VFO selection, frequency, mode and squelch.
- Background AX.25/APRS, DTMF, POCSAG and Morse decoders. [Recorded signals](ax25-validation.md) cover satellite I/Q, terrestrial packet audio and DTMF calibration tones. The [I/Q player](recordings-browser.md) also decodes AX.25.
- [Test matrix](testing.md#full-test-matrix) with hardware options for the parallel probe, receiver control, sustained reception and repeated dual recording checks.
- Full-block motion detection and raw I/Q clips verified on [three radar recordings with optical references](motion-validation.md).
- Pluto TX/RX backend, [Transmitter mode](duplex-ui.md), [continuous streaming and finite bursts](validation.md#real-pluto-and-rtl-sdr), live RX monitoring, watchdog and verified shutdown.
- TX preview, push-to-talk and file inputs, AM and sidebands, NFM, WFM with optional RDS, Morse, RTTY, AX.25 packets, binary data, Robot 36 images, carrier, two tones and I/Q replay.
- WAV recording, peak-triggered I/Q clips, Activity Atlas, per-device LO trim and optional hardware readback.
- SDRSharp/Gqrx benchmark plus an eight-application SDR ecosystem source audit and roadmap.

## Remaining acceptance work

- Exercise the GUI, audio monitoring, high-rate recording and device disconnect paths under sustained load. Exercise additional SoapySDR modules and check hardware underrun reports.
- Check Robot 36 from live or recorded RF I/Q. Compare clock estimates against an independent reference on authorized legacy Wi-Fi captures and measure throughput under impairments.
- Extend heuristic allocation recovery with standard-specific scheduling and coding. LTE/NR and full automatic allocation discovery remain open.
- Check absolute frequency and power with a calibrated receiver and attenuator. Exercise long-duration duplex and hardware faults.
- Verify hosted CI and publish checksummed GPLv3 open-source artifacts; Developer ID/notarization is optional.

## Next receiver packages

- Compare live station identity and RadioText with an independent receiver at a site with a strong RDS carrier. The [local survey](wfm-stereo-rds-design.md#local-field-survey) found weak pilots and no complete groups.
- Check local AX.25/APRS reception, off-air signaling tones, Morse and POCSAG. Compare local moving and stationary scenes with independent timing.
- Additional decoders and transport/video codecs.
- Configurable RF/AF bandwidth and calibrated real-world DSP fixtures.

## Further product ideas

- Signal notebook with tags, notes and capture links, a command palette and power-saving mode.
- Additional video formats and SSTV modes, protocol payload views, and broader remote-source controls.
- Phase-calibrated multi-antenna direction finding and remote SDR sources.

See the [requirements audit](audit.md) and [validation log](validation.md) for the evidence behind this status.
