# Transmitter mode

Switch the active pane with **Transmitter** (⌃⌘T). Switching and previewing keep TX off. Choose a device in **Radio**. Native Pluto and [SoapySDR output](#soapysdr-output) accept I/Q. The [RTL Oscillator](#rtl-oscillator) pack offers keyed frequencies on eligible tuners. If another pane already owns it, select that receiver and use **Add Transmitter Pane** to keep the receiver visible. Finish any recording or armed clip, stop scanning and remove a second VFO first. To switch from the oscillator to another available transmitter, use the same radio menu.

To keep listening on the RTL-SDR, use **Add Pane** for Pluto first. For three views, select the Pluto receiver and choose **Add Transmitter Pane**. The two Pluto views share a single duplex session and sample rate. Reception briefly restarts as the driver enters or leaves duplex. The transmitter also shows Pluto’s own RX spectrum. On a narrow pane the controls and monitor stack. The send and stop buttons stay at the bottom.

I/Q transmitters use native Pluto or SoapySDR 0.8. The [PortaPack Mayhem source list](https://github.com/portapack-mayhem/mayhem-firmware/blob/next/firmware/baseband/CMakeLists.txt) provides a comparison for the signal generators below. HackRF requires a compatible SoapySDR plugin. Hardware testing covers Pluto transmission. The available tuning range and rates come from the selected radio.

## RTL Oscillator

For a first text link, use [Fundamental text at 325 MHz](325mhz.md) with a separate receiver. The keyed clock and fixed reference presets use the same 32-FSK frame and different clock settings. Match the preset and symbol duration at both ends.

Enable **RTL Oscillator** in **Settings → Plugins**, restart after changes, then select a local RTL-SDR with a unique serial in **Transmitter → Radio**. The shortcut **Receiver → RTL Oscillator…** opens the same page. **Preview** shows the requested frequency and predicted PLL steps without opening hardware. **Send** checks the extended librtlsdr 0.9 interface, tuner input, R820T/2 identity, 28.8 MHz reference and PLL lock. Radiated power and range are uncontrolled. Use a cleared or shielded path.

- **Once** plays a single cycle. A carrier lasts 250 ms.
- **Timed burst** repeats or trims the pattern to 10–3,600,000 ms. Use **Once** for complete frames.
- **Continuous** repeats until **Stop** (⌘.) or a fault. **Hold to Send** stops on release or loss of focus. Switching to Receiver cancels the run. The final status reports tuner standby and USB close. Only a separate receiver can confirm the signal has ended.

| Source | What the tuner does |
| --- | --- |
| Carrier, alternating tones, stepped sweep, three positions | Hold one position, alternate between two, step across a span or run the original three-position test. |
| FSK text, fundamental text | Send a short CRC-8 frame or a [32-FSK CRC-16 frame](hardware-setup.md#send-and-receive-fundamental-text) with independent synchronization. |
| Binary data | Use bits, hex, UTF-8 or **Open File…** for 1–512 raw bytes, most significant bit first. |
| Morse, RTTY | Shift between mark and space. Morse gaps park on the lower tone. RTTY uses ITA2 with 1.5 stop bits. Check the actual PLL spacing in Preview. |
| AX.25 frame | Send an NRZI UI frame with bit stuffing and FCS at the selected slow rate. A matching direct FSK decoder is required. Standard Bell 202 receivers use a different waveform and speed. |

A single tuner PLL cannot generate simultaneous tones, arbitrary I/Q, audio modulation, SSTV, controlled output power or silent key-up intervals. For those workflows select an appropriate I/Q transmitter. **Stop** remains available during [scripted sequences](scripting.md#send-a-sequence).

## Start and stop

1. Match **Output** to the physical connection. The initial antenna setup has 0 dB external attenuation and −89.75 dB TX gain. Set the actual pad and gain. Changing paths resets gain to −89.75 dB.
2. Enter **TX frequency** in MHz, TX bandwidth and the shared sample rate. Use the desired carrier or channel center. Leave **I/Q shift** and **RX center** on Auto unless you need specific oscillator settings. Check the displayed target and peak limit.
3. Choose **Source** and use **Preview** to inspect the generated or recorded I/Q spectrum without opening a radio stream. The plot shows a short sample window. At 2,097,152 S/s the 4,096-point preview has 512 Hz bins. **Estimated peak** uses the strongest bin and its neighbors. It works best for an isolated carrier. With modulation, the strongest component can be a sideband. You can also drop a file onto the source’s file field. The live microphone starts only for a transmission.
4. In **Continuous**, press **Start Transmitting**. Generated signals continue until you stop them. With files, text and images, turn **Loop** off to stop at the end of the content. A final partial buffer is padded with zeros. With **Loop** on, playback repeats.
5. Press **Stop / TX Off** at any time, including during startup. A switch to **Receiver** (⌃⌘R), changes to the RX session, closing the pane, lost input or quitting also end transmission. After verified shutdown, returning to Receiver restores the available previous device and tuning. Press **Start** to listen again.

The two presets replace the signal, frequencies, gain, rate and burst length while preserving your selected mode and physical path. **1.5 GHz +100 kHz** selects −30 dB TX gain. Review the settings before starting.

## SoapySDR output

From an idle, independent Transmitter pane, **Connect Radio…** opens the SoapySDR setup. From Receiver choose **Connect Radio… → SoapySDR**. Identify the device and channels, then **Read Capabilities → Use Transmitter**. This replaces the current receiver in that pane. Use **Add Pane** first if you want another radio to stay on. Set TX port, rate, bandwidth and gain using the plugin’s reported values. A fixed 0 dB device is supported. Invalid gain readback prevents transmission. Choose a source and check the preview before transmitting.

A driver may report a broader frequency range than the board accepts. Its gain units can also have a different zero point. On the [tested Pluto module](validation.md#plugin-radio-and-speaker-checks), 59 dB corresponded to −30 dB of native TX gain. Never transfer those values to another driver without checking. The requested signal frequency and the oscillator frequency are shown separately. Choose a signed I/Q shift if the proposed oscillator would fall outside the board’s tuning range.

The plugin reports whether stream shutdown completed. Independent power measurements require separate equipment. For simultaneous RX and TX on one Pluto, use the native receiver and **Add Transmitter Pane**. Avoid opening the same physical radio through two drivers.

## Checking a carrier

1. Select **Carrier**, enter `325` in **TX frequency (MHz)** and press **Preview**. The target is 325.000000 MHz. To request 0.1 Hz above 325 MHz, enter `325.0000001`. Entering `325.1` adds 100,000 Hz.
2. With the default bandwidth, Auto places the Pluto oscillator 100 kHz away to separate the carrier from any leakage at the oscillator frequency. At the lower limit, the oscillator is at 325.100000 MHz and the digital shift is −100 kHz. The two add up to 325 MHz. Setting a signed **I/Q shift** manually changes the oscillator to keep the target fixed. Clear the field to restore Auto. When sending a carrier, ChromaSDR uses the oscillator and sample rate reported by Pluto to correct small tuning differences. **Radio readback** shows the adjustment when it applies.
3. When comparing with a second receiver, tune its center a little to one side. For example, use 325.250000 MHz and a 2.048 MS/s rate on the RTL-SDR. This keeps both 325 and 325.1 MHz away from the receiver’s center notch. Compare the same peak before, during and after a burst. The Pluto monitor chooses a nearby center automatically.
4. Compare the target with the receiver’s estimate separately from the oscillator readback. Two independent radios can disagree by hundreds of hertz. At 325 MHz, 1 ppm is 325 Hz. Calibrate **LO trim** against a known reference. A single comparison between the two radios cannot identify which clock is off.

For a modulated signal, leave room for its sidebands inside the device range. **I/Q file** and **Zero I/Q** set the oscillator directly. Recorded signals retain their positions relative to the recording center.

## Sources

| Source | Controls and behavior |
| --- | --- |
| Carrier, Two tones | One complex tone at the requested frequency or two tones centered around it at the specified separation. |
| AM, NFM, WFM | Select a test tone, local audio file or microphone. Set AM depth or FM deviation. Use audio gain for recorded or live input. |
| USB, LSB, DSB | Upper, lower or both sidebands with a suppressed carrier and 300–3,000 Hz voice band. The same three audio inputs are available. |
| CW Morse | Enter text, select 5–60 words per minute and choose whether to repeat. |
| RTTY | ITA2 text with 1.5 stop bits. Set 25–300 baud and 10–2,000 Hz shift. Defaults are 45.45 baud and 170 Hz, with mark above center. |
| Binary data | Choose FSK, OOK or AFSK over FM. Enter bits, hexadecimal bytes or UTF-8 text up to 4,096 bits (512 bytes). Data is sent most significant bit first without packet framing. Set bit rate and the frequency shift or AFSK tones. |
| AX.25 packet | Enter source and destination callsigns with optional SSIDs, up to 256 printable ASCII characters and FM deviation. This sends a direct unnumbered information frame at 1,200 baud using Bell 202 tones. Loop adds one second of zero I/Q between frames. |
| SSTV · Robot 36 | Choose a still image. A 320 × 240 frame takes 36.91 seconds including the header. |
| SSTV · PD120 | A 640 × 496 frame takes 127.01 seconds including the header. |
| I/Q file | Replay a ChromaSDR recording, SigMF pair, WAV-IQ or raw C8, C16 or CF32 file. Recordings with a known rate are resampled. Raw input uses the selected sample rate. Set the output LO explicitly. |
| Zero I/Q | Feed zero samples to the device. The RF chain is active and LO leakage is possible. |

For a voice check, select **NFM → Microphone** in Continuous mode. Use **Hold to Talk** for momentary operation or **Start Transmitting** for hands-free operation. macOS may request access to the default microphone on first use. Releasing the momentary control stops capture and TX. Use **Stop / TX Off** for hands-free operation.

For a packet preview, choose **AX.25 packet**, enter a source callsign, check the destination and edit the text. Use Continuous with Loop off for a complete frame. A short burst can cut a frame in the middle. Use **Binary data** when you want to set the exact bits and symbol rate yourself.

For either SSTV format, choose **Continuous**, select an image, check the thumbnail and set the FM deviation. Leave **Loop** off for one frame. The encoder preserves the aspect ratio and adds black margins where needed. With **Save WAV…** you can [check a single frame locally](sstv-pd120.md#send-or-save-a-picture).

For station data, select **WFM** and enable **RDS station data**. Enter a nonzero hexadecimal PI, a station name of up to eight characters and optional RadioText of up to 64 characters. The multiplex includes the 19 kHz pilot and 57 kHz RDS subcarrier. Leave enough time for repeated station name and text groups. A short preview cannot establish that a receiver has decoded the message.

## Timed bursts and levels

To automate a series of sends, open the [Python console](scripting.md#send-a-sequence) with the transmitter selected. Run **Transmit a Sequence** for two timed steps, or **Send Morse Once** for a complete message. Stop cancels the remaining steps.

Choose **Burst**, enter a duration and press **Transmit Burst** to send once. A burst takes at most 1,048,576 complex samples. The panel uses the shorter of that sample budget and the path limit. At 30.72 MS/s the maximum is 34.133 ms. The limits on total burst length apply only in Burst mode. Continuous mode supplies successive non-cyclic blocks of 32,768 samples in one session.

| Setup | Physical connection | TX gain in 0.25 dB steps | Peak limit | Burst length |
| --- | --- | --- | --- | --- |
| Cable + pad | Cable or dummy load with at least 30 dB external attenuation | −89.75 to −20 dB | −10 dBFS | 10–1,000 ms |
| Antenna | Antenna, with actual external attenuation entered | −89.75 to −30 dB | −20 dBFS | 10–250 ms |

## Interpreting the result

On Pluto the receiver and transmitter use the same sample rate. A request for 3,072,000 S/s may display 3,071,999 S/s after hardware rounding. The 2,097,152 and 3,072,000 S/s settings have been exercised with live streaming in a release build. Available higher rates can exceed sustained USB bandwidth.

The live display tracks elapsed time, submitted complex samples, average USB transfer rate and sampled digital peak. Queued data can briefly raise the average above the nominal sample rate. An average below 95% of the requested rate for two consecutive measurement intervals triggers a warning. The source, host or USB link may be falling behind. Try a lower rate. These figures do not measure radiated power.

**TX off verified** means the backend completed shutdown checks, including disabled DDS outputs and maximum attenuation after configuring hardware. An unverified shutdown remains visible and blocks further transmission on that session. Check the radio independently.

On December 18, 2026, a single press of **Transmit Burst** completed a 100 ms zero-I/Q burst on the Antenna path at 2,440 MHz and −89.75 dB gain, while the RTL-SDR pane played 97.4 MHz audio. The app displayed **TX off verified · burstComplete**. After both radios stopped and the app closed, a separate libiio read at 12:52:20 UTC found the TX LO at 2,440,000,000 Hz, gain at −89.75 dB, port A and all four DDS outputs at zero.

For an offset carrier inside the usable RX span, the local comparison uses a separate 2,048-point spectrum on incoming I/Q buffers with no display averaging or peak hold. It compares the largest level in the target bin and two bins on either side before requesting TX and during transmission. The panel shows peak frequency, levels, difference and frame counts. USB buffering, RX gain changes, other signals and internal coupling can affect this reading. A missing window is reported as insufficient data. Zero I/Q has no tone target.

## Local regression checks

```sh
swift build --product ChromaSDRTests
CHROMASDR_TEST_FILTER='TX signal' .build/debug/ChromaSDRTests
CHROMASDR_TEST_FILTER=transmitter .build/debug/ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER=duplex .build/debug/ChromaSDRTests
CHROMASDR_TEST_FILTER=pluto .build/debug/ChromaSDRTests
```

The transmitter tests cover device selection, independent pane ownership, focus, interruption and failed shutdown. The duplex tests cover the offscreen SwiftUI host, presets, caps, direct transmission, cancellation, identity checks, application window tracking, waveform and RX measurement. The Pluto tests exercise the test driver, fault handling, watchdog and cleanup. Generated devices live in the developer-only `ChromaSDRFixtures` target. See [validation](validation.md) for live radio evidence.
