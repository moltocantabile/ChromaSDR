# Multi-Device Workspace Design

There is no fixed pane count. See the [three-pane check](validation.md#three-pane-radio-test) for a live example.

## Model

Each independent receiver has its own `ReceiverSession` with the following resources.

- Device descriptor and open `SDRDevice`.
- Receiver configuration and last applied configuration.
- Spectrum analyzer, demodulator, scan engine, IQ recorder, and diagnostics.
- Receive/capture/scan session IDs and shutdown task.
- Throttled UI snapshots.

A `ReceiverWorkspace` owns sessions, layout selection, linked tuning, and audio arbitration. SoapySDR, rtl_tcp and SpyServer descriptors are explicitly registered and preserved across local discovery refreshes. Paired receiver and transmitter panes share one `DuplexRadio` session with a native Pluto backend. The session replaces the pane’s normal RX lease and blocks a second owner of the physical radio.

## Layout

- **Single** shows the active pane at full width. Other sessions continue running. Select a pane in the sidebar to bring it forward.
- **Columns** shows panes side by side. Choosing this layout with one pane creates a second pane.
- **Rows** stacks panes for narrower windows. **Grid** arranges them in multiple rows and columns. Split layouts add a second pane if needed.
- **Add Pane** uses the most recent split direction, defaulting to columns. The workspace returns to **Single** when one pane remains.

A mode change applies to the selected pane. For simultaneous RTL reception and both Pluto views, add the Pluto receiver, select it and choose **Add Transmitter Pane**. The workspace keeps the same pane count and layout when you switch modes.

Independent receivers have separate tuning, DSP and recording controls. Paired views share the Pluto hardware and sample rate. Entering and leaving duplex briefly restarts the active Pluto receiver.

## Audio and Linking

- Pane selection directs keyboard commands. Adding or selecting a pane preserves the current speaker source. The sidebar marks the monitored pane with a speaker icon.
- **Audio** transfers speaker monitoring explicitly. The workspace processes requests in order, muting the previous source before enabling the next. Each pane uses its own output selection on startup, including **System Default**.
- Linked tuning is opt-in. A change to the receiver center propagates to other receivers within driver representation limits. Reported RF ranges are advisory. A skipped pane keeps its tuning. The range warning clears on a successful linked tune or when you turn linking off. Unrelated errors remain visible.
- Linked sample rate is not forced because RTL-SDR and Pluto support different rate sets.

## Lifecycle and Resources

- A device has a single owner. Its paired transmitter uses that same physical connection.
- Workspace shutdown stops sessions in parallel, then joins all consumer/shutdown tasks.
- Capture finalization is per session and always completes before that session's device closes.
- Each Metal view owns its texture and history ring. UI updates remain capped at 20 Hz per pane.
- At high rates, check the per-receiver throughput and drop counters. USB bandwidth, memory and DSP capacity depend on the host.

## Tests

- Independent start/stop and configuration.
- Closing one pane does not stop another.
- Duplicate physical-device selection is rejected.
- Linked tuning distinguishes an RF warning from an unrepresentable driver value.
- Audio arbitration never has two active outputs.
- Capture and scan cleanup remain session-local.

## Two channels per radio

For simultaneous FM and WFM on RTL-SDR and Pluto, run the optimized harness with two slices per radio. These example rates place the RTL WFM channel on 107.5 MHz.

```sh
swift build -c release --product ChromaSDRStress
caffeinate -i .build/release/ChromaSDRStress --device both \
    --frequency 106632800 --rate 3200000 --pluto-rate 3072000 \
    --pluto-frequency 2400000000 --slices 2 --seconds 75 --cycles 2 --timeout 210
```

Each `session_results` entry includes rate, frame counts, bank timing and slice outputs. In the combined slice list, session 0 is RTL-SDR and session 1 is Pluto. Compare `processed_frames` with the corresponding receiver’s frame count. Both radios must stream in each cycle. The harness checks demodulator output separately from the app’s speaker.

## Sustained reception

Connect one RTL-SDR and one Pluto and release both devices from other programs. Build in release mode. Run a short check first, then increase `CHROMASDR_SOAK_SECONDS` to 7200 for two hours. The hardware test requires this variable and accepts 1–86,400 whole seconds. Without it the normal suite exercises simulators.

```bash
swift build -c release --product ChromaSDRTests
CHROMASDR_TEST_FILTER='radio soak hardware' CHROMASDR_SOAK_SECONDS=15 \
  CHROMASDR_SOAK_RTL_HZ=107500000 caffeinate -i .build/release/ChromaSDRTests
```

The default mode is `fm`. Set `CHROMASDR_SOAK_MODE=wfm` for stereo processing on both receivers and reports of pilot presence, stereo lock, valid RDS groups and decoded metadata. Tune the RTL to a local broadcast carrier in whole Hz. Its default is 107.5 MHz at 2.048 MS/s. Pluto runs at 2.4 GHz and 2.097152 MS/s. The Pluto check exercises DSP on live samples without assuming a broadcast signal at that frequency.

Each device has its own long-lived stream, continuity tracker, 2,048-point FFT and demodulator. The harness checks startup tuning and rate, then times the overlap from the later first processed buffer. Both streams must reach the deadline on fresh data. Progress prints every minute and at completion. No I/Q or audio files are written.

The test fails on a missing device, ambiguous device selection, startup exceeding 10 seconds, a stall over 5 seconds, early EOF, an indexed gap, invalid audio or spectrum output, or uncleared readback after stop. Each progress report compares the cumulative 48 kHz audio frame count with the sample count, allowing two frames for resampling. Hardware reports from five seconds onward require cumulative throughput of at least 95% of the configured rate. A failed receiver cancels its peer and both stop. The sample indices cover the host queue from adapter to consumer. They cannot reveal losses before the adapter writes the indices.

The [two-hour WFM run](validation.md#two-hours-of-simultaneous-wfm) reached 7,200.002697 seconds of simultaneous processing with no indexed gaps or drops. RTL and Pluto delivered 100.0002% and 99.6823% of their nominal rates. Neither showed stereo lock or valid RDS groups. The [broadcast checks](wfm-stereo-rds-design.md#recorded-broadcast-results) cover decoded metadata separately.

The sustained test holds both tunings fixed. During a [hardware retune](validation.md#physical-retune-and-shutdown-checks), already queued samples retain their old tuning. The first block from the restarted source marks a discontinuity even when only gain or frequency correction changes. The index continues from the last delivered sample, so a restart alone adds no dropped samples. An unchanged tune or a DSP-only edit keeps the current source.
