# Hardware Setup

ChromaSDR loads hardware libraries at runtime. It selects an available local receiver automatically. Use **Refresh Devices** (⌘R) after plugging in a radio. You can also use **Connect Radio…** or open a recording.

### Driver locations

Install only the libraries needed by your devices. Use a build that matches the architecture of the running app. For a custom installation, set the relevant variable to the absolute path of the library file before starting the app or probe. A shell variable exported in Terminal applies to processes launched from that shell.

| Variable | Library | Standard locations |
| --- | --- | --- |
| `LIBRTLSDR_PATH` | `librtlsdr` | `~/Library/Application Support/ChromaSDR/Drivers/librtlsdr.dylib`, then Homebrew |
| `LIBIIO_PATH` | libiio 1.x | `/Library/Frameworks/iio.framework`, then Homebrew’s `libiio.1.dylib` |
| `CHROMASDR_SOAPY_LIBRARY` | SoapySDR 0.8 | Homebrew’s `libSoapySDR.0.8.dylib` or `libSoapySDR.dylib` |
| `CHROMASDR_LIBPYTHON` | [Python console](scripting.md), CPython 3.11–3.15 | Versioned Homebrew frameworks, then `/Library/Frameworks/Python.framework/Versions/Current/Python` |

An absolute driver override selects that file exclusively. The Python worker tries the override first and continues searching if needed. For Homebrew, the app checks an absolute `HOMEBREW_PREFIX` first, then `/opt/homebrew` and `/usr/local`.

For example, run these commands from the project root with a custom RTL-SDR installation. Replace the example path with the installed file.

```sh
export LIBRTLSDR_PATH="/path/to/librtlsdr.dylib"
swift run ChromaSDRProbe --list
dist/ChromaSDR.app/Contents/MacOS/ChromaSDR
```

## RTL-SDR

Install `librtlsdr` with your package manager or build the driver from source. For the [oscillator experiment](325mhz.md), use a compatible build of the extended 0.9 driver with tuner register access, individual gain stages, bandwidth control and clock readback. Place it in the per-user Drivers folder above to use it when launching from Finder.

With librtlsdr 0.9, ChromaSDR completes a synchronous USB read before retuning. This driver [crashed during cancellation of queued transfers](validation.md#concurrent-reception-and-recording) on the test Mac. A failed synchronous read clears the active configuration and allows a restart. Other versions use queued reads when both asynchronous entry points are available. If the asynchronous read returns a negative status, reopen the device before trying again. The app never retries the tune automatically.

- Under **RF input**, use the driver default or select the tuner, Direct I or Direct Q if wired. Auto I/Q chooses the corresponding direct input below the reported ADC clock and returns to the tuner at higher frequencies. **Read RF input** refreshes the current path. A driver may report the tuner type and PLL lock without reporting a numeric span. The direct sampling clock describes the digital path. Usable bandwidth still depends on the front end, filters and aliasing.
- Start at 2.048 MS/s. When switching back from a radio whose rate the RTL-SDR cannot use, the app selects 2.048 MS/s if available.
- For fixed gain, open [RF Gain](receiver-workspace.md#tune), select **Manual**, enter dB and press Return. Check **Readback** while receiving. A 32.0 dB request produced 32.8 dB on the tested tuner.

## Pluto-Compatible SDR

The native adapter uses libiio’s USB backend. It configures the AD9361 receive channels and reads interleaved I/Q from `cf-ad9361-lpc`.

The adapter reads the board’s RX and TX ports and oscillator ranges separately. A warning preserves an out-of-range target. The tests used a Rev.B-compatible unit with an AD9363 front end and a nominal 325–3800 MHz range. Other Pluto-compatible boards may differ. Use the frequency range reported by the discovered device and verify the antenna and front-end variant before tuning outside common ranges.

- Start at 2.097152 or 3.072 MS/s. At 30.72 MS/s, the [live pace display](validation.md#pluto-sample-delivery) showed only 20.1% of nominal despite zero queue loss. Lowering the rate to 3.072 MS/s restored full pace on the tested radio.
- RF bandwidth: no wider than the selected sample rate.
- Gain: manual around 30–50 dB for initial observation, then adjust for the antenna and band.

## Diagnostics

- **Missing receiver or changed USB address** — Choose **Refresh Devices** (**⌘R**). The app can recover a moved RTL-SDR or Pluto by a unique, available serial match. Review the settings before restarting. If the device remains unavailable, check USB and the native library, then select the intended receiver.
- **USB read timeout (-7)** — Reconnect the affected RTL-SDR and refresh the device list. After starting, check that the spectrum peak and floor update. The radio can acknowledge a tuning request even when sample delivery stalls.
- **Frozen RTL-SDR** — If the app reports a [repeating 1,880-sample pattern](validation.md#rtl-sdr-sample-repetition), unplug and reconnect only the affected RTL-SDR. Choose **Refresh Devices**, confirm the receiver and restart. The app stops the stream and leaves USB reset to the operator.
- **Slow RX** — Check [Receiver Diagnostics](receiver-workspace.md#inspect). After a 0.5 s warm-up the app compares processed samples with the nominal rate over intervals of at least two seconds. The warning appears below 80% on local radios and clears at 90% or higher. Check USB or lower the sample rate. The measurement includes transport and DSP delays.
- **RTL sample check** — Alongside processing pace, [Receiver Diagnostics](receiver-workspace.md#inspect) shows persistent patterns after two seconds. At most two levels per I/Q component can mean low input or low gain, even at 100% processing pace. Check the antenna, selected input and gain against a known signal. Four identical 1,880-pair periods can indicate stale samples or a periodic signal. Check again after retuning. These sampled checks leave live data, recording and decoding unchanged.
- **Overload** — Reduce gain or increase external attenuation. Strong signals can raise the noise floor across the span.

### Pluto receive levels

The native driver reads the IIO format for both I and Q. On the tested board, the ADC supplies signed 12-bit values in 16-bit USB words. The receiver scales by 2,048. Earlier builds scaled those words by 32,768 and displayed levels about 24.08 dB lower. Review saved absolute squelch, clip and spectrum thresholds. The relative signal-to-noise ratio and hardware gain are unchanged. The TX stream on the same board uses full-width 16-bit samples.

## SoapySDR

ChromaSDR handles CF32 and signed CS8/CS16 I/Q. Integer streams use the native full-scale value reported by the driver.

Install [SoapySDR](https://github.com/pothosware/SoapySDR) 0.8 and the matching hardware module, for example [SoapyRTLSDR](https://github.com/pothosware/SoapyRTLSDR). The optional runtime loads when you request a connection. The app looks in the usual Homebrew library directories. Set `CHROMASDR_SOAPY_LIBRARY` to an absolute library path and `SOAPY_SDR_PLUGIN_PATH` to the module directory for a custom installation.

1. Stop other applications and panes using that physical radio. Native and plugin names can refer to the same USB hardware.
2. Choose **Connect Radio… → SoapySDR**. Enter driver arguments such as `driver=rtlsdr`. Add a serial when several radios match. RX and TX channels are numbered separately from zero.
3. Click **Read Capabilities**, choose a rate and tune, then **Connect**. Use **RF input** on radios with multiple advertised antennas. Changing the input refreshes its frequency ranges.
4. To check the driver separately, run `swift run ChromaSDRProbe --soapy driver=rtlsdr --frequency 97400000 --frames 64 --seconds 5`. This opens a receiver.

For a radio advertising TX, **Use Transmitter** switches the current pane. Add a pane first to keep another receiver running. Select the TX port, rate and bandwidth, then check the waveform, frequency and gain in [Transmitter](duplex-ui.md#soapysdr-output). The probe option `--tx-check` configures and reads the transmitter without activating a sample stream. It changes radio settings. Use it with `--soapy`, a frequency in Hz, a supported rate and a driver gain in dB.

## Remote rtl_tcp and SpyServer

Choose **Connect Radio…** in the workspace and enter a known host, port, frequency and sample rate. rtl_tcp also supports manual gain. SpyServer selects gain on the server. ChromaSDR connects only to the address you provide.

**Connected** appears when reception starts. After a connection failure, dropped stream or **Stop**, the endpoint remains selected and editable. Correct the settings and press **Retry** or Return. **Clear Errors** dismisses the message. **Disconnect** removes the endpoint from the device picker and selects an available local radio if one is free.

## Transmitter

Choose [Transmitter](duplex-ui.md) in a pane and select a Pluto, or use [SoapySDR](#soapysdr) to select a plugin transmitter. Set the waveform and physical connection. Choose **Continuous** to stream until Stop or the end of a file. Choose **Burst** for a short timed waveform. The backend checks the radio and settings before sending and reports shutdown when the session ends. Use a second receiver pane to monitor another radio.

The command-line probe has two independent actions. `--preflight` checks the hardware configuration and readback without sending a waveform. `--burst` sends one finite waveform directly. Both finish with a TX-off check and return an error if shutdown is unverified. If multiple Plutos are available, select one using `--serial SERIAL` or `--uri usb:BUS.ADDRESS.INTERFACE`. The probe checks the serial again at configuration time.

| Connection | Options | Maximum TX gain | Maximum peak | Longest burst |
|---|---|---:|---:|---:|
| Cable and pad | `--cable --external-attenuation DB` with the actual 30–60 dB external pad | −20 dB | −10 dBFS | 1 s |
| Antenna | `--antenna` with optional `--external-attenuation DB` from 0–60 dB, default 0 | −30 dB | −20 dBFS | 250 ms |

Each burst is limited to 1,048,576 complex samples. The probe accepts `--waveform tone` and `--waveform silence`. Silence produces zero I/Q and still activates the TX chain. For a tone, the probe takes the oscillator frequency in Hz with `--frequency`. The optional signed `--tone-offset` in Hz defaults to zero. Specifying both adds them to obtain the nominal RF target. In the [app](duplex-ui.md#checking-a-carrier), enter that target directly. For example, the app’s automatic carrier at 325 MHz uses the equivalent of `--frequency 325100000 --tone-offset -100000` at its default bandwidth.

For tones, compare `tx_target_hz` with `tx_readback_tone_hz`. The latter combines the reported oscillator frequency and sample rate with the generated I/Q. It estimates the configured signal. Measuring absolute RF accuracy requires an independent reference.

The following commands build the probe and check a 100 ms zero-I/Q configuration at 2.4 GHz with maximum transmitter attenuation.

```bash
swift build -c release --product ChromaSDRDuplexProbe
.build/release/ChromaSDRDuplexProbe --preflight --antenna \
  --attenuation -89.75 --waveform silence --duration 0.1
```

The following command sends that burst once. Check the reported identity, gain and shutdown result.

```bash
.build/release/ChromaSDRDuplexProbe --burst --antenna \
  --attenuation -89.75 --waveform silence --duration 0.1
```

## OTA validation

Build with `swift build -c release` and close any app using the radios. The [validation tool](../scripts/ota-validation.sh) starts an independent RTL-SDR capture for each Pluto antenna carrier. Set `PLUTO_SERIAL` and `RTL_SERIAL` for your pair, or pass `--pluto-serial` and `--rtl-serial`. This example plans two passes at the test site's 325 MHz frequency.

```bash
scripts/ota-validation.sh --dry-run --frequency-hz 325000000:0.20:-30:-20 \
  --rtl-gain 43.9 --repeat 2
```

Omit `--dry-run` to send. Repeat `--frequency-hz` to build an ordered list. Each entry takes `HZ[:SECONDS[:GAIN_DB[:PEAK_DBFS]]]`. Enter 80–250 ms in seconds. The tool uses a 100 ms duration, −40 dB gain and −20 dBFS peak by default. Set `--bin-dir` to use a different build. Use the [Python console](scripting.md#send-a-sequence) for other waveforms and stream lengths.

Look in `dist/validation/ota-*/result.json` or the chosen `--artifacts` directory. Each step records the command, Pluto readback and shutdown, receiver I/Q and trigger time. Exit 0 requires external RTL matches on every step. Exit 2 means inconclusive reception and exit 1 means a failed run. A weak external result allows the remaining steps to run. A failed hardware step ends the sequence. A narrow tone estimate helps inspect a weak result but cannot establish a pass by itself. Use `scripts/ota-validation.sh --self-test` to check the tools offline.

### Check a saved RTL-SDR burst

First record 4–10 seconds of quiet I/Q at the intended RTL frequency, sample rate and fixed gain. Use a separate file for this check.

```sh
uv run --python 3.12 scripts/verify-ota-iq.py /path/to/quiet.iq \
  --target-hz 1500100000 --preflight
```

Exit 0 means the recording passed continuity, digest, repeated-sample, target and guard checks. Exit 1 indicates an unsuitable baseline. Review the number of distinct I and Q values too. A stream with only two levels per component can pass the quiet check even when receiver sensitivity is poor. Check the antenna and RF input path before relying on that receiver for an independent measurement.

The [offline verifier](../scripts/verify-ota-iq.py) reads an 8–300 s native RTL-SDR `.iq` capture and its matching JSON sidecar. Keep the target and ±20 kHz inside the passband, use fixed gain and leave at least four quiet seconds on either side of the burst. Supply the independently recorded trigger time with its UTC offset. This example uses the [second 1.5001 GHz tone](validation.md#independent-tone-check), which had fresh I/Q but no match.

```sh
uv run --python 3.12 scripts/verify-ota-iq.py /path/to/capture.iq \
  --target-hz 1500100000 --burst-utc 2026-12-18T00:22:17.840Z
```

The verifier checks the digest, sample count, continuity and repeated data. A match requires a short burst within ±5 kHz of the target, at least 10 dB above both baseline and adjacent spectrum for four consecutive windows, stable pre/post levels and onset within one second of the trigger. Without a trigger it reports spectral candidates only. Exit codes are 0 for a match, 1 for no match and 2 for invalid input. No radio is opened.

### Check the RTL tuner oscillator

The R820T/2 has a tunable local oscillator. Leakage can appear at several frequencies. The [measured component](validation.md#rtl-oscillator-tracking) followed **four times** the programmed frequency. With an oscillator near 325 MHz, look near 1,300 MHz on the independent receiver. The [fundamental text mode](#send-and-receive-fundamental-text) listens in the selected band with Pluto. This experiment has no calibrated RF output, power control or guaranteed range. Use a shielded path or a suitable cleared test setup.

#### Send a pattern from the app

1. Select a local RTL-SDR with a unique USB serial. Choose **Transmitter → Radio → RTL Oscillator** or use **Receiver → RTL Oscillator…**. The [RTL Oscillator pack](duplex-ui.md#rtl-oscillator) starts enabled.
2. Enter the **oscillator** center in MHz. Choose **Three positions** for a low, middle and high tone in sequence, or **FSK text** for 1–12 UTF-8 bytes. For text choose two, four or eight tones and set **Symbol rate**. Start at the default 4 baud. Preview shows the duration and expected fourth harmonic. USB timing and the PLL settings determine the fastest usable rate. A missed deadline stops the frame.
3. Start the separate receiver. Choose **Once** and **Send** to run one pattern or **Stop** to interrupt. The app checks the tuner, the 28.8 MHz reference and the extended librtlsdr 0.9 interface at send time. **Standby accepted** and **Device closed** describe driver responses. Use the second receiver to verify the signal ended.

Eight alternating low/high symbols synchronize the frame. The outer tones use −2,900 Hz and +3,700 Hz relative to the oscillator center. Four-tone mode places its two inner tones at −1,250 Hz and +2,050 Hz, leaving extra room near the center. Eight-tone mode spaces the tones evenly and rounds them to whole Hz before PLL rounding. The app sends a one-byte length, the UTF-8 payload and a CRC-8 over length and payload (polynomial `0x07`, initial value zero). It groups bits MSB first into one, two or three bits per symbol for 2-, 4- or 8-FSK. Zero selects the lowest tone. The final group is zero-padded on the right. Raw bit rate excludes the cost of synchronization, framing and opening the tuner. Closing the oscillator panel, switching modes or changing devices cancels the pattern.

#### Receive an app message with Pluto

Leave Pluto free for the monitor. The following example uses Python 3.12, NumPy and libiio v1. Start it before sending from the app. Wait for `READY` and allow at least one quiet second on each side of the frame. Increase the recording time for longer messages.

```sh
uv run --python 3.12 --with numpy python -B scripts/rtl-lo-check.py \
  --monitor-seconds 45 --frequency-hz 325000000 --observe-harmonic 4 \
  --gain-db 56 --pluto-offset-hz 250000 --symbol-seconds 0.25 \
  --output dist/validation/message.npz
```

For faster frames, replace `--symbol-seconds 0.25` with the matching rate and tone count, for example `--symbol-rate 128 --tones 8`. The [192-baud check](validation.md#fast-messages-from-the-signed-app) used `--symbol-rate 192 --tones 8`. This setting carries 576 raw bit/s. A 12-byte message takes 46 symbols, about 240 ms plus tuner startup and shutdown. If the app misses a deadline or the monitor reports a weak symbol, try a lower rate. Add `--calibration` for **Three positions** with the default tone count.

Use a fresh output path for each run. The monitor stores measured spectral levels and metadata. It searches for the preamble and estimates timing and clock offset without receiving a copy of the message. `FRAME CRC OK` includes the decoded text and weakest symbol margin in dB. Use `--analyze dist/validation/message.npz` to repeat the check offline.

#### Send and receive fundamental text

Use an R820T/2 with the extended librtlsdr 0.9 driver, individual gain stages and PLL readback. Use a shielded setup or an authorized test frequency. Radiated power is uncontrolled. Keep both devices idle before opening the panel.

1. Select the local RTL-SDR. Choose **Receiver → RTL Oscillator…** and **Fundamental text**. For receive only, select a compatible receiver and choose **Receiver → Fundamental Text…**.
2. Enter the **Oscillator center** in MHz or choose **Presets**. The oscillator keys 32 nearby positions. Check the displayed PLL span before sending. All positions must fit the supported tuner range and the same PLL divider. A short symbol also needs fast register updates. Move the center or increase the duration if the tuner misses a deadline.
3. Match the center, **Symbol duration** and keyed clock setting on both ends. Choose a separate idle receiver and click **Start Listening**. The app selects an advertised rate of at least 65,536 S/s, favoring the tested 2,097,152 S/s. It tries tuning up to 315 kHz above or below the signal, then falls back to the signal center. Check the selected tuning and rate. Adjust gain within the reported range. For direct tones, **Clock (ppm)** is the expected relative frequency error of the received signal. The default +2 ppm matched the test pair.
4. Enter 1–12 UTF-8 bytes. For uppercase text, **Pack A–Z** can shorten the frame. Check the predicted span, encoding and rate, then choose **Once → Send Text** or **Continuous → Start**. **Stop** interrupts sending. **Stop Listening** releases the receiver.
5. Leave the listener running for successive messages. It searches for a preamble and validates length, CRC-16 and text encoding for each frame. The most recent 100 verified messages stay in the panel. A miss leaves the transcript unchanged. A stream gap discards the current frame.

**Pack A–Z** is off by default. Use it when both ends have packed text support. It accepts 4–12 uppercase letters, spaces, periods, commas, question marks and exclamation points. Other messages keep their original UTF-8 encoding. The listener recognizes either format automatically. The preview shows **Packed** or **UTF-8** and counts eight bits per original input byte for the displayed text rate. At 250 ms per symbol, packing `HELLO WORLD!` reduces airtime from 34.5 to 26.5 seconds.

At [915 and 920 MHz](validation.md#fundamental-text-on-other-carriers), start with 32 baud. The 64 and 128 baud settings are experimental. Direct detection needs sufficient signal strength and uses the measured clock offset of the test pair. Radio response varies substantially by frequency. A completed send confirms tuner operation only. Reception on another pair or another frequency may require recalibration. **FSK text** uses a different frame format.

#### Test the 325 MHz fundamental

Choose **325 MHz · Keyed clock**. The oscillator and an in-band clock line carry the same symbols. At 250 ms per symbol, a two-byte message takes 14.5 seconds. The [live measurements](325mhz.md) recovered ten consecutive messages at this setting. The faster 187.5 ms option is experimental. Check the receiver’s clock setting, gain and processing pace if it misses frames.

For a comparison, choose **325 MHz · Fixed reference**. At durations of at least 0.5 seconds the receiver tracks a stationary line and reads data from the LO alone. The [earlier trials](validation.md#continuous-text-at-325-mhz) show how weak LO tones and intermittent reference acquisition affect this mode.

##### Earlier slotted byte diagnostic

The [direct-only experiment](../scripts/rtl_lo_direct.py) uses an R820T/2 with the extended 0.9 driver and a Pluto receiver fixed at 325.315 MHz. Release both devices first. Use a cleared or shielded path. The tuning sequence may radiate and its power is uncalibrated.

Set `RTL_SERIAL` and a withheld `TEST_BYTE` in 0..255. Use a new output directory. Allow about 40 seconds including setup, warm-up and two closed controls. This configuration records about 3.4 MiB of narrowband complex samples.

```sh
uv run --python 3.12 --with numpy python -B scripts/rtl_lo_direct.py \
  --serial "$RTL_SERIAL" --pluto usb: --byte "$TEST_BYTE" \
  --slots 16 --blocks 48 --output dist/validation/direct
uv run --python 3.12 --with numpy python -B scripts/rtl_lo_direct.py \
  --analyze dist/validation/direct
```

Only accept **SUPPORTED CANDIDATE** when the byte matches the withheld value. A random mask changes each slot’s tone mapping. A nearby line in the 325 MHz recording supplies the phase reference. The search range and reference spacing were measured on one pair of radios. If the line is absent or drifts inconsistently the decoder reports **UNVERIFIED**. This is a slotted measurement with known observation boundaries and no CRC. It does not synchronize a free-running text receiver.

Each block lasts about 31.25 ms. For the fastest setting with five accepted bytes in five trials on this pair, use `--slots 14 --blocks 48` (about 26 seconds per byte). The default adds two more observations. At 12 slots with 48 blocks the decoder accepted four of five bytes. At 16 slots with 32 blocks it accepted two of five. Both faster settings took about 22 seconds per byte. See [measured rates](validation.md#in-band-clock-tracking-at-325-mhz). To record a negative control, replace `--serial "$RTL_SERIAL" --byte "$TEST_BYTE"` with `--closed-control` and choose a separate output directory.

##### Comparing the fourth-harmonic reference

The [one-byte test](../scripts/rtl_lo_fundamental.py) measures a weak, slowly keyed signal at 325 MHz. It uses both devices and the extended 0.9 driver. Release both radios first. The [reference measurements](validation.md#direct-reception-at-325-mhz) around 1,300 MHz correct for drift. Only the 325 MHz recordings carry the coded byte.

Choose a fresh destination with about 1 GiB free. Allow about three minutes. Pass the selected RTL serial and one byte from 0 to 255. Keep the byte private until the decoder has reported its prediction.

```sh
uv run --python 3.12 --with numpy python -B scripts/rtl_lo_fundamental.py \
  --serial "$RTL_SERIAL" --pluto usb: --byte "$TEST_BYTE" \
  --output dist/validation/fundamental
uv run --python 3.12 --with numpy python -B scripts/rtl_lo_fundamental.py \
  --analyze dist/validation/fundamental
```

Check for **SUPPORTED CANDIDATE** and compare the first byte with the withheld value. The archive omits the byte, tuner readbacks and the order of the two positions in each pair. A low-confidence recording can still produce a ranking. This diagnostic uses a longer code and a separate measurement schedule from the app’s fast text frames.

#### Run a paired measurement

The [probe](../scripts/rtl-lo-check.py) takes the requested **oscillator** frequency in Hz. It accounts for the tuner’s initial 3.57 MHz intermediate frequency. `--observe-harmonic` changes only the independent receiver’s observation band. Leave it out for the fundamental. The probe requires NumPy, librtlsdr and libiio v1. Set `LIBRTLSDR_PATH` and `LIBIIO_PATH` for nonstandard installations. Close other users of the two devices before a joint check.

```sh
uv run --python 3.12 --with numpy python scripts/rtl-lo-check.py --self-test
uv run --python 3.12 --with numpy python scripts/rtl-lo-check.py \
  --serial "$RTL_SERIAL" --pluto usb: --frequency-hz 325000000 \
  --observe-harmonic 4 --gain-db 56 --pluto-offset-hz 190000 --no-dither \
  --blocks 16 --key-pairs 32 --seed 81321 --message OK \
  --output dist/validation/rtl-oscillator
```

Use a fresh directory for each run. This example writes about 288 MiB of I/Q. The first four pairs of each eight-pair group train a clock and bandwidth estimate. The remaining four pairs test the estimate with unseen bits. To check for false positives, repeat the command with `--closed-control`, omit `--serial` and `--no-dither`, and choose another output directory. The negative control leaves the RTL closed.

With `--analyze DIRECTORY` the tool reads existing captures without opening either radio. Omit `--key-pairs` and `--message` when capturing to compare three oscillator settings in rotating order instead. Closed-device controls bracket each trial. The [initial three-position checks](validation.md#rtl-oscillator-experiment) illustrate how to distinguish a fixed spur from a signal that follows tuning.

## Validation Status

Both physical SDRs were discovered through their native tools and validated with live receive probes. The generic macOS USB inventory was empty, so use `iio_info` and the RTL-SDR tools rather than `system_profiler` for discovery checks.

For a timed run of both physical receivers, see [sustained reception](multi-device-design.md#sustained-reception).

To check simultaneous startup, recording and replay across repeated restarts, attach one RTL-SDR and one Pluto. Reserve about 510 MB for this example.

```sh
swift run -c release ChromaSDRProbe --parallel --frames 10 --seconds 3
scripts/stress.sh --device both --cycles 2 --seconds 5 \
  --frequency 107500000 --rate 3200000 \
  --pluto-frequency 1500000000 --pluto-rate 3072000 \
  --record-dir "$(mktemp -d)"
```

The probe prints one result per connected radio. In the stress run, `--frequency` and `--rate` configure RTL-SDR. The Pluto defaults are 2.4 GHz and 2.097152 MS/s. Use `--device pluto` with the ordinary frequency and rate options for Pluto alone. The JSON reports overlap per cycle, readbacks, minimum processed samples per second and verified recordings. A dual run requires positive delivery overlap in each cycle. Each hardware cycle of at least two seconds must sustain 95% of the requested rate, even if the host reports zero queue loss.

## Application Bundle

Create a local `.app` bundle without Xcode:

```bash
scripts/build-app.sh
open dist/ChromaSDR.app
```

The bundle is ad hoc signed and locally verified. GPLv3 open-source releases can be distributed this way with checksums; Developer ID signing and notarization are optional enhancements.
