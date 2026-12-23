# Receiver workspace

Selecting a receiver activates its pane, including when you use the keyboard. Click **Start** or press Space to start or stop the active pane. If no radio is listed, connect one and refresh the device list, choose **Connect Radio…** or [open a recording](recordings-browser.md).

Every pane starts in **Receiver** (⌃⌘R). Choose **Transmitter** (⌃⌘T) to switch that pane to the [transmitter controls](duplex-ui.md). For simultaneous reception and transmission, click **Add Pane** first and switch the pane with the Pluto.

The sidebar selects the [workspace layout](multi-device-design.md#layout). **Columns**, **Rows** and **Grid** add a second pane when needed. Use **Add Pane** for more receivers and **Add Transmitter Pane** on a Pluto receiver to share its hardware. **Single** shows the active pane at full width. Use the close button beside a pane to end that session.

The footer follows the active pane. It shows the selected VFO frequency and mode, input rate, RF gain, FFT size, squelch and live noise floor as space allows. An offset VFO can differ from the center frequency above the plot. Check the speaker indicator to see which pane is playing. Recording status, scan progress and errors appear as needed.

## Satellite tracking

1. In a receiver pane choose **Satellite tracking** beside Start. In a narrow pane look for the globe. Load a local TLE or paste its two lines with an optional name.
2. Enter the station’s latitude and longitude in decimal degrees, with negative values for south and west. Enter altitude in metres. **Predict Passes** shows the sky path, rise, peak elevation and set in local time. Old elements can put the pass in the wrong place.
3. Choose an audio mode, enter the nominal downlink frequency, then select **Doppler On**. The receiver starts. The dial stays at the downlink while the selected VFO’s mixer follows the calculated shift. The pane shows its signed correction in Hz. A manual retune or **Doppler Off** ends tracking.

The model uses [SGP4](https://celestrak.org/publications/AIAA/2006-6753/) and WGS-84 station coordinates. It assumes a geometric horizon with no terrain or refraction and approximates UT1 with UTC. The correction applies to the audio path. Raw I/Q recordings, raw traffic decoders and SSTV keep their original tuning. The app uses your local elements and station coordinates without a network lookup.

## Traffic and airband

Use **Decoders → ADS-B** for 1090 MHz aircraft reports, **UAT · 978 MHz** for basic and long aircraft downlinks or **AIS** for the two channels around 162 MHz. **Tune & Start** centers one VFO and starts raw I/Q. The lists offer **Copy CSV** and a scope button with a north-up plot of recently reported positions. The plot is centered on the contacts. It does not infer the receiver location. Use **Nearby** to focus on the main cluster when distant reports compress the local view. **All** keeps every recent position. Switch from the offline **Plot** to **Map** for online Apple Maps tiles. See [decoder coverage](receiver-benchmark.md#specialized-receivers).

For airport surface positions in ADS-B, set a nearby reference using **Set surface position reference**. This resolves the ambiguity in a pair of surface reports. A tilde marks a non-ICAO address. UAT uses its own position data and reports corrected symbols.

Feed outputs start off. With live reception running, expand **Beast TCP output** for 1090 MHz or **NMEA UDP output** for AIS. **Start Beast TCP** accepts local clients at `127.0.0.1:30005` by default, with sample-relative 12 MHz timestamps. **Start NMEA UDP** sends [AIVDM sentences](https://gpsd.gitlab.io/gpsd/AIVDM.html) to the chosen host and port, initially `127.0.0.1:10110`. Both views show sent and dropped counts. Stop the feed when finished.

**⌘O** opens I/Q recordings. The player automatically chooses ADS-B for recordings centered at 1090 MHz or UAT at 978 MHz with 2–6.4 MS/s, and AIS at 162 MHz with 96 kS/s–6.4 MS/s. You can change decoders manually. Changing decoders rewinds playback.

For **VHF airband**, enter a voice channel, choose 25 or 8.33 kHz spacing and press **Listen AM**. For example, channel 118.035 maps to 118.033333 MHz. Use the arrow buttons for adjacent channels. **Scan airband** groups candidate peaks by channel.

## Scan a group

Use **Scan Channels → Custom range** to enter lower and upper frequencies in MHz, a step in kHz and a listening mode. For a three-channel FM scan, enter 97.3, 97.5 and 100, then choose WFM. Uncheck **Hold on activity** to visit each channel at the selected dwell.

For a one-time scan, check **Schedule**, pick local start and end times, then click **Schedule Scan**. Keep the Mac awake and the app open. Starting during the selected interval runs the remaining portion. At the end, a receiver started by the schedule stops. A receiver that was already active keeps listening to the last channel. **Stop Scan** lets you stay on a channel early.

Choose **Channels** by **Scan Band** and a saved Frequency Manager group or a preset. The 100 kHz FM grid includes 97.4 MHz. US FM, marine voice and weather have separate lists. **Start at** initially picks the channel nearest the dial. Scanning preserves rate, gain and squelch. **Speaker** follows the workspace audio controls.

Dwell starts at the first fresh tuned spectrum. **Hold on activity** compares the channel with the median spectrum floor, excluding the DC bin. The default threshold is 12 dB. Reception continues until one second of quiet. Peak and minimum hold use timed scans. **Next** advances once and **Skip** omits the channel until the next run. **Stop Scan** keeps listening. A manual retune also ends the scan.

## Tune

- Press **⌘F** and enter a frequency. `107.5`, `107500000` and `107500 kHz` all tune 107.5 MHz. Press Return or click the return arrow to tune. Escape, Tab and Shift-Tab restore the current center without retuning.
- The chevrons beside the frequency move the receiver center. From top to bottom they move up ten steps, up one, down one and down ten. **Auto** chooses a step by band. A fixed step stays with its pane through layout and mode changes. For example, with a fixed 12.5 kHz step the double arrows move 125 kHz. Press ↑ or → to increase the frequency and ↓ or ← to decrease it. Hold Shift for ten steps. These keys tune the active receiver. While editing a field, they move the cursor or selection. Press Return to apply a frequency or Escape to leave the field before tuning.
- [Explore the spectrum](spectrum-interaction.md) to inspect a signal, tune with a click or adjust the scale.
- Open **VFO** to offset the selected channel inside the current span. **Match receiver center** clears that offset. Use the plus button to add a second channel on an independent receiver. The selected VFO feeds speaker monitoring and WAV recording. The full receiver span feeds the spectrum and I/Q recording.
- Press **⌘B** to bookmark the selected VFO or **⌘L** to open Frequency Manager. The editor keeps drafts separate as you switch entries. **Save Changes** (⌘S) stores the selected draft. **Apply to Active Pane** tunes the edited settings and closes the manager without saving. Save any edits you want to keep before closing. Leaving the frequency text unchanged preserves fractional hertz from a spectrum click.
- Choose **Mode** below the frequency. Turn on **Audio** to hear its selected VFO. Adding or selecting a pane leaves the speaker source unchanged. Turn on **Audio** in the other pane to switch. A speaker icon marks the monitored pane in the sidebar. In a narrow pane, the volume slider moves to **Audio Output**.
- For supported radios, choose **RF Gain → Manual**. Enter the gain in dB to one decimal place and press Return, or drag the slider and release it to apply. Check **Readback** during reception to see the value reported by the hardware.

Stopping reception keeps the **Audio** setting for the next start. A speaker without waves and **Audio starts with receiver** indicate that monitoring is enabled but the receiver is stopped.

## Decode a signal

Choose **Mode → SSTV** to receive [Robot 36](sstv-validation.md) or [PD120](sstv-pd120.md). The decoder reads the VIS header to select the format. Use one VFO. Selecting SSTV centers the radio on the selected channel and uses FM for audio monitoring. If the receiver is stopped, press **Start**. The panel shows sync and line count. A preview fills in from the top about once a second. At **Frame complete**, choose **Save PNG…** for a 320×240 Robot 36 or 640×496 PD120 image. During the next preview, **Save Last PNG…** saves the previous complete image. **Return to FM** ends image decoding while reception continues. The **Last SSTV image** remains available under **Decoders** for export.

The decoder reads the centered I/Q stream independently of speaker volume, squelch and audio processing. A signal gap or retune resets synchronization. Changing to another mode or offsetting the VFO leaves SSTV.

Use **Decoders** beside Mode or scroll to the **Decoders** section below the tuning controls. For [ADS-B, UAT, AIS or VHF airband](receiver-benchmark.md#specialized-receivers), choose the corresponding section. Expand **AX.25 / APRS**, **POCSAG**, **Morse · CW** or **DTMF** for the decoder switch, settings and results. For packet radio, start with FM on the channel frequency.

## Record

| Action | Shortcut | Result |
|---|---|---|
| Capture I/Q | ⇧⌘I | Start or stop a raw recording. Pick native I/Q, SigMF or WAV-IQ and the sample encoding in the adjacent menu. |
| Record WAV | ⇧⌘R | Start or stop 48 kHz demodulated audio. Recording works with speaker monitoring off. |
| Arm Clip | ⇧⌘C | Arm or cancel a single I/Q capture. Before arming, open the adjacent dBFS control and enter a trigger from −110 to 0 dBFS in 0.1 dB steps or use its slider. |

**Arm Clip** waits for 50 ms of continuous history. The first block whose peak reaches the threshold sets the trigger at the start of that block. The saved clip includes 50 ms before that point and 200 ms starting there. Each span rounds up to a whole complex sample. At 1.024 MS/s the clip contains exactly 256,000 samples. A gap before the trigger restarts the history. A gap after the trigger cancels the clip.

The WAV filename and **Play WAV** remain available after stopping. Click the filename to reveal the recording in Finder. Opening a WAV through **⌘O** or the [recording library](recordings-browser.md) (**⇧⌘O**) leaves playback paused. **Play WAV** starts it immediately.

While receiving, run **Timed I/Q Capture** in the Python console to save 0.5 seconds under a new filename each time. The `capture` command accepts `duration_seconds` from 0.1 to 60. It counts complex samples and rounds a fractional sample up. At 1.024 MS/s the example saves 512,000 samples, even if processing takes longer than half a second. An optional `path` must point to an unused `.iq` filename in `chromasdr.capture_directory`, with no existing JSON sidecar.

Stopping the script, stopping reception, retuning the receiver or encountering a sample gap discards the unfinished capture. A stall of three seconds or a total wait exceeding three times the requested duration plus two seconds also ends the capture.

## Inspect

Open **Receiver Diagnostics** to compare processed I/Q samples per second with the stream's nominal rate. After a half-second warm-up, the app measures consecutive intervals of at least two seconds. **Slow RX** appears on native and SoapySDR receivers below 80% and clears at 90% or higher. Check the radio connection or choose a lower sample rate. Network replay sources can run at their own pace. The app leaves the rate unchanged. This measures processing pace through the receiver, including transport and DSP delays. Queue loss counts gaps in the indexed host stream separately. Neither measurement verifies the physical sample clock.

Open **Analysis** by the frequency display while receiving. **Energy** compares mean power with the detection threshold. **Interference** reports changes and **Channel Occupancy** counts active channels across the receiver span. Use **Save Reference Trace** to compare later measurements against the same frequency grid.

**Signal Metrics** describes the full spectrum. Entropy and flatness indicate how evenly power is distributed across bins. Spectral crest compares the peak with the mean. The 99% occupied bandwidth, noise floor and fraction of bins above the noise threshold describe the whole span, which can include multiple stations. **Allocation Sensing** estimates clusters from FFT magnitudes. Identifying a protocol or a scheduler requires additional decoding.

Open **Processing** to adjust I/Q balance, remove DC, blank impulses or change audio filters, automatic gain and spectral noise reduction. Raw I/Q recording preserves the original samples. Turn on **Audio** to monitor the result.

Select the active tool a second time to close it. Use **⌃⌘A** for Analysis and **⌃⌘P** for Processing. The settings chevron shows or hides the receiver grid. On larger plots the floor and ceiling sliders appear below the spectrum. **Range** also provides reset and automatic fitting.

| Section | Controls |
|---|---|
| Settings grid | Sample rate, gain and trim where supported, squelch, FFT analysis, NFM tones in FM mode or stereo and RDS status in WFM mode |
| Audio Output | Output device, speaker rate and volume |
| Decoders | ADS-B, UAT, AIS, VHF airband, SSTV, AX.25/APRS, POCSAG, Morse and DTMF |
| Analysis | Activity Atlas, spectrum history, signal metrics, RF sensing, reference traces and motion clips |
| Processing | Audio filters, noise reduction, AGC, impulse blanking and I/Q correction |
| UDP Audio and rigctld | Streaming and local radio control |

In FM mode, **NFM · CTCSS / DCS** follows the selected VFO’s deviation, de-emphasis and tone squelch settings. Each VFO remembers its own settings when you leave FM and return. In WFM mode, **Weak FM** narrows the channel and uses mono audio. Turn it off for full stereo. To reduce steady hiss, enable **Processing → Audio Processing → Noise reduction**. With Weak FM on, the filter estimates the background in the narrower audio band. Select **Music** beside **Noise reduction** for a noisy song. Start at 12 dB, −70 dBFS and 0.5 s. The longer analysis window adds about 43 ms of delay. Compare the same passage using the [I/Q player](recordings-browser.md#compare-weak-fm-audio).

Open **WFM · Stereo / RDS** for the station name, RadioText, flags, valid groups and error counts. Try the [recorded broadcast](wfm-stereo-rds-design.md#paced-rtl_tcp-replay) without hardware.

Stop reception before using **Scan Band**. It covers the full receiver span even when the plot is zoomed in. Results appear below the scan controls. Choose **Show All** to see more than the first four peaks.

- Click a frequency to tune the selected VFO without starting reception or changing speaker monitoring.
- Click **Listen** to tune that result, start the receiver if stopped and switch speaker monitoring to this pane. Choose an audio mode first. **Listen** is unavailable during a scan, recording or transmission session.

Choosing another device clears the results.

## Hamlib control

Open **rigctld · Receive Only** in the pane to control. Enable the server and copy its bound address. The default is `127.0.0.1:4532`. Use a different port for each pane. Any local process can connect while the server is on.

With Hamlib installed, query frequency, mode, passband and selected VFO from Terminal.

```sh
rigctl -m 2 -r 127.0.0.1:4532 f m v
```

| Command | Effect |
|---|---|
| `F 100025000` | Move the selected VFO to 100.025 MHz if it lies inside the displayed receiver span. Tune the receiver center in the app first for larger moves. |
| `M USB 0` | Switch to USB. Available modes are AM, CW, USB, LSB, FM, WFM, SAM, DSB and IQ. IQ selects raw samples. |
| `V VFOB` | Select the second slice after adding it in **VFO**. Use `V VFOA` to return. |
| `L SQL 0.5` | Set squelch to −55 dBFS. The scale runs from 0 at −110 dBFS to 1 at 0 dBFS. Read it with `l SQL`. |

The reported passband is the receiver sample rate in Hz. A mode change accepts 0, −1 or the existing width. Other widths, split operation and PTT are unavailable through this interface. Choose **Transmitter** in a compatible pane to send a burst.

Direct TCP clients can send one short or long command per line. For example, `f` and `\get_freq` return one line of digits. Setters reply with `RPRT 0` on success. Errors return a negative `RPRT` code. Prefix a command with `+` for extended replies with a command header, labeled fields and a final status. Send `q` to close the connection.
