# Operating ChromaSDR

In the [receiver workspace](receiver-workspace.md), select a device and click **Start**. Press **⌘F**, enter a frequency such as `107.5`, `107500 kHz` or `107500000`, then press Return. Escape restores the current center frequency. Each frequency field shows its own errors and allowed range.

Click the [spectrum](spectrum-interaction.md) to tune the receiver center. Option-click to move just the selected VFO. Scroll to zoom and drag to pan. **Range → Fit Signal** adjusts the dBFS scale once using the visible bins. Changing devices restores the full span and default scale.

Right-click the trace or waterfall to tune or set [markers A and B](spectrum-interaction.md#compare-two-frequencies). **Markers** shows B − A in Hz and dB, the highest displayed levels and changes from a compatible reference. **Tune VFO** moves the channel to a marker and keeps the receiver center fixed.

The four chevrons beside the frequency tune the receiver center. Single arrows move one step and double arrows move ten. Choose **Auto** for a band-specific step or select a fixed size.

**Receiver** and **Transmitter** switch the current pane in place. For three views, start the RTL-SDR, choose **Add Pane** for the Pluto receiver, then use **Add Transmitter Pane** with Pluto selected. The two Pluto views share one radio. Use **Grid**, **Columns** or **Rows** to arrange the panes. Choosing a different pane preserves the speaker source. Use **VFO** for a second channel on one receiver.

Use [**Analysis**](receiver-workspace.md#inspect) for live signal metrics and reference traces. **Processing** provides filters, noise reduction, automatic gain and I/Q correction.

Choose **Mode → SSTV** for automatic Robot 36 or PD120 image reception. **Decoders** jumps to the AX.25/APRS, POCSAG, Morse and DTMF controls. To try a full image locally, [save a picture as an SSTV WAV](sstv-pd120.md#send-or-save-a-picture), open it with **⌘O** and choose **Decode SSTV…**. Use **Save PNG…** or look for the next picture.

Use **Connect Radio…** for rtl_tcp or SpyServer. After a connection failure or **Stop**, you can edit the settings and choose **Retry**. **Disconnect** removes the endpoint and selects a free local radio if available.

| Action | Shortcut |
|---|---|
| Select Receiver or Transmitter | ⌃⌘R or ⌃⌘T |
| Start or stop the active receiver | Space |
| Refresh devices | ⌘R |
| Edit receiver center frequency | ⌘F |
| Tune the active receiver up or down | ↑ or → to increase, ↓ or ← to decrease. Hold Shift for ten steps. |
| Toggle Analysis or Processing | ⌃⌘A or ⌃⌘P |
| Bookmark the selected VFO | ⌘B |
| Open Frequency Manager | ⌘L |
| Start or stop I/Q capture | ⇧⌘I |
| Start or stop WAV recording | ⇧⌘R |
| Arm or cancel a peak-triggered I/Q clip | ⇧⌘C |
| Browse saved recordings | ⇧⌘O |
| Open an I/Q or WAV file | ⌘O |
| Play or pause in a player | Space |
| Close the player | Esc |
| Show keyboard shortcuts | ⌘/ |

## Channel scanning and traffic decoders

Enable **Channels** for group scans or **Traffic** for the live airband and traffic controls in [Settings → Plugins](plugins.md).

- Choose **Channels** beside **Scan Band** to cycle through a saved group, FM channels, US marine voice or NOAA weather. Pick the first channel and dwell. **Hold on activity** waits for quiet before moving on. **Skip** excludes a channel for the current scan. **Stop Scan** leaves reception running.
- In **Decoders → VHF airband**, choose 25 or 8.33 kHz spacing, enter a channel and click **Listen AM**. The label and actual carrier can differ. **Scan airband** searches the voice band.
- Open **Decoders** and use the ADS-B, UAT or AIS tuning button to receive raw I/Q at 1090, 978 or 162 MHz respectively. See [plots, maps, Beast TCP and NMEA UDP](receiver-workspace.md#traffic-and-airband). The aircraft and vessel lists also work with suitable I/Q recordings. The scope button plots recent positions offline. **Copy CSV** copies the current list. See the [field checks](validation.md#traffic-reception).

## Broadcast FM and RDS

Choose **WFM** and tune the selected VFO to a broadcast FM station. For faint voices, turn on **Weak FM** next to the mode menu. It narrows the RF channel, reduces the effect of unreliable samples and limits mono audio to 5 kHz. The 19 kHz reading compares the strongest spectral peak near the stereo pilot frequency with the adjacent noise over two seconds. Even pure noise can show a peak. For steady hiss, try **Processing → Audio Processing → Noise reduction** with Weak FM enabled. Start with 12 dB of reduction. Try [Music](wfm-stereo-rds-design.md#music) for a song, then compare the sound of the cymbals and vocals at the same volume. Lower the reduction if they sound muffled. Turn Weak FM off for full bandwidth and stereo. Open **WFM · Stereo / RDS** below the plot. Stereo follows the 19 kHz pilot. RDS requires a complete group with four valid blocks to establish synchronization. A retune clears the previous station’s metadata.

To see metadata without a radio, start the [Cambridge replay server](../scripts/rds-gui-replay.py) from the project root.

```sh
uv run --python 3.12 scripts/rds-gui-replay.py
```

Use **Connect Radio…** with rtl_tcp, `127.0.0.1`, the printed port, 96 MHz, 2.048 MS/s and 0 ppm. In **WFM**, look for `BBC Camb`, PI `C41A` and RadioText. Tune to 97.5 MHz for a blank channel, then back to 96 MHz. See the [replay guide](wfm-stereo-rds-design.md#paced-rtl_tcp-replay) for local file and port options.

Run `scripts/rds-broadcast.sh --wideband` to check [recorded broadcasts](wfm-stereo-rds-design.md#reproduce-the-broadcast-checks) without hardware. The test downloads and verifies two University of Cambridge I/Q recordings. It checks BBC Camb, Cam FM and Radio 1 on separate frequencies, plus RadioText and a traffic announcement change on the longer recording. The [live RTL-SDR measurements](validation.md) found weak pilots and no complete RDS groups.

## Packet decoding and motion clips

Under **Decoders**, open **AX.25 / APRS** or **DTMF** and enable the decoder for the selected VFO. Run `scripts/ax25-iq.sh` to check [recorded satellite I/Q](ax25-validation.md) through FM demodulation and AX.25 decoding. For packet audio and DTMF calibration tones, `scripts/ax25-broadcast.sh` downloads the WA8LMF disc image (about 254 MB) or accepts a local ISO path.

For a recording with the FM packet channel at its center, press **⌘O**, open the I/Q file, select **AX.25** and press **Play**. The player rewinds on decoder changes. It shows the latest 64 verified packets and a running total. The [NO-84 example](validation.md#recorded-packets-in-the-app) includes positions, messages and telemetry. Speaker audio can stay off.

To try **Decoders → POCSAG** without a radio, start the [synthetic paging signal](pocsag-validation.md) with `uv run --python 3.12 scripts/rds-gui-replay.py --pocsag 1200 --port 0`. Use **Connect Radio…** with rtl_tcp, the printed host and port, 152.840 MHz, 2.048 MS/s and 0 ppm. Choose FM and 1,200 baud, then enable the decoder. Look for a tone-only call, `12345` and `CHROMA SDR`.

For automatic clips, start receiving, leave **Arm Clip** off, then open **Analysis → Motion Clip**, switch on **Enable** and choose **Arm**. The default 6 dB threshold applies to changes in spectral peaks. The recorder keeps raw I/Q with up to 100 ms of pre-roll and 500 ms of post-roll. **Reset** clears the buffer and the four-clip count. A transmitter or interference can also trigger a clip. Run `scripts/motion-replay.sh` to check [recorded radar scenes with optical references](motion-validation.md).

## Local automation

The [Control and Python packs](plugins.md) provide the HTTP API and script console. The receiver also supports Hamlib.

Open **Local Control API** in the toolbar. Keep the default TCP port `8765`, enter another port, or enter `0` for automatic assignment. Enable the listener and use the port shown beside **Listening on**. The server binds only to `127.0.0.1` and issues a fresh bearer token each time you enable it.

Supply the token through `CHROMASDR_TOKEN` or `--token-file`, then run `swift run ChromaSDRControlCLI --port 8765 status` with the displayed port. The CLI follows the active pane. Use `tune` to move the receiver center and `vfo-tune` to move just the selected slice within the current span.

While receiving, check `status` for the device's available `readback` values and a live `spectrum` summary. After a retune, watch for the new center frequency and an advancing `spectrum.sampleCount`. See the [Control API guide](control-api.md) for field definitions, recording controls and examples.

For [Hamlib clients](receiver-workspace.md#hamlib-control), enable **Network → rigctld · Receive Only** in the desired pane. With the default port, run `rigctl -m 2 -r 127.0.0.1:4532 f m v` to read frequency, mode, passband and selected VFO. Any local process can connect while this listener is enabled.

For a [timed I/Q recording](receiver-workspace.md#record), start a receiver and run **Timed I/Q Capture** in the Python console. Each run saves 0.5 seconds of contiguous samples under a new filename. Scripts can request 0.1 to 60 seconds.

## Recording and analysis

1. While receiving, pick a format beside **Capture I/Q** to record the full span. Stop capture to finalize both files. For a [one-shot clip](receiver-workspace.md#record), enter a peak level and choose **Arm Clip**. After 50 ms of continuous history, the first qualifying block sets the trigger at its start. The file includes 50 ms before that point and 200 ms from it. Each span rounds up to a whole complex sample.
2. Choose **Record WAV** to save the selected VFO’s audio even with the speakers muted. Squelch inserts silence. Changing the selected VFO ends the recording. **Play WAV** starts the last saved file immediately.
3. Press **⇧⌘O** to search the [recording library](recordings-browser.md) by frequency, mode or filename. Press Return to open an item. WAV audio opens paused. **Done** returns to your search results. For files elsewhere, press **⌘O** or drop a recording onto the receiver window. Keep the JSON sidecar with native I/Q and ChromaSDR WAV-IQ files. SDRangel stereo I/Q WAV files with a supported `auxi` header carry their own metadata. Either half of a matching SigMF pair opens the dataset.
4. In the I/Q player, click the spectrum or type a frequency in MHz to [tune within the recording](recordings-browser.md#tune-across-an-iq-recording). With audio enabled, WFM shows stereo lock, RDS PI, station name and RadioText. The player supports seeking and 0.5× to 4× target speeds. For a faint broadcast, enable **Audio**, select **WFM** and compare [Weak FM, Noise Reduction and Music](recordings-browser.md#compare-weak-fm-audio) at 1×. For Robot 36 or PD120, play a recording that includes the VIS header or choose **Mode → SSTV** in a single-VFO receiver and press **Start**. The SSTV panel previews incoming rows. Save completed Robot 36 (320×240) or PD120 (640×496) pictures as PNG. Run `scripts/sstv-replay.sh` to reproduce the [ISS and ARISSat-1 images from archived audio](sstv-validation.md). On 20 or 30.72 MS/s recordings, selecting **802.11a/g** rewinds to inspect FCS-verified unprotected OFDM beacons and probes. The [pilot tracker](ofdm-channelization-design.md) reports sampling clock offset after 16 usable symbols.
5. Under **Analysis**, turn on **Save History** while receiving. **Activity Atlas** shows traces for this device and can set a sensing reference. Match frequency and sample rate to compare bins. The largest change keeps its sign.
6. In **Settings → LO trim (ppm)**, type up to four decimal places and press Return, or use the 0.01 ppm stepper. Positive trim raises the programmed oscillator frequency while keeping the dial unchanged. The app remembers the value per device. **Reset trim** returns it to zero. [Receiver Diagnostics](receiver-workspace.md#inspect) compares the processed sample rate with the nominal rate. **Slow RX** on a local radio means the app is falling behind even if the host queues show zero drops. Check USB or choose a lower rate.

## Data and diagnostics

- The app stores bookmarks in `~/Library/Application Support/ChromaSDR/bookmarks.json`.
- The [recording library](recordings-browser.md) lists saved I/Q, clips and WAV audio from `~/Library/Application Support/ChromaSDR/Recordings/`.
- Native I/Q and WAV-IQ sidecars store SHA-256 and up to 4,096 sample gap positions. SigMF exports use SHA-512 in the metadata file. Full sequential playback checks the digest at EOF. Starting from a nonzero offset skips this check. Legacy files without a digest remain readable.
- Activity Atlas stores up to 180 traces across all receivers under `~/Library/Application Support/ChromaSDR/Activity/`. History is opt-in at one slice per second per active pane.
- `ChromaSDRProbe` prints discovered devices, sample counts, peak frequency, peak level, noise floor, and resolution bandwidth.
