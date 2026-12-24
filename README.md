<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/ChromaSDR-Dark.png">
    <img src="assets/ChromaSDR-Light.png" alt="" width="104" height="104">
  </picture>
</p>

<h1 align="center">ChromaSDR</h1>

<p align="center">
  <a href="https://github.com/moltocantabile/ChromaSDR/releases/download/v0.1.0-beta/ChromaSDR-0.1.0-beta-macos.dmg"><strong>Download the macOS beta (.dmg)</strong></a> ·
  <a href="https://github.com/moltocantabile/ChromaSDR/releases/tag/v0.1.0-beta">Release notes</a> ·
  <a href="#try-it-without-a-radio">Try it without a radio</a> ·
  <a href="docs/operating.md">Operating guide</a> ·
  <a href="docs/plugins.md">Plugins</a>
</p>

ChromaSDR is a native macOS app for software-defined radio. Listen to stereo FM and read RDS station data on one radio while a second plots aircraft from ADS-B reports. Each local or network receiver has its own spectrum and waterfall. Two independent VFOs let you tune separate channels within one receiver’s bandwidth.

![ChromaSDR receiving a synthetic rtl_tcp stream with two VFOs marked on the spectrum and waterfall](docs/screenshots/dual-vfo.png)

- **Find intermittent signals.** Scan a channel list and pause on activity. A peak trigger can save a burst with 50 ms of preceding I/Q. Compare saved spectra in Activity Atlas, measure occupied bandwidth and see which channels are busy.
- **Track and decode.** [Predict satellite passes](docs/receiver-workspace.md#satellite-tracking) and follow a downlink with Doppler correction. Decode AX.25 packets, plot ships from AIS reports or watch an SSTV image arrive line by line.
- **Retune a recording.** Save the full receiver span as I/Q, then replay it to hear a station you missed. On 20 or 30.72 MS/s recordings, inspect individual 802.11a/g beacons and their clock offsets.
- **Transmit and monitor.** Preview a waveform, then send voice, packets or images through a supported transmitter. On a supported duplex radio, tune the receive and transmit panes independently. The experimental [RTL Oscillator](docs/325mhz.md) sends short text frames that a second receiver can verify by CRC.

Seven feature packs ship with the app. Install native spectrum tools, control a receiver over Hamlib or the local HTTP API, or use Python to automate captures and transmission sequences.

## Install the beta

On **Apple silicon with macOS 14 or later**, open the [disk image](https://github.com/moltocantabile/ChromaSDR/releases/download/v0.1.0-beta/ChromaSDR-0.1.0-beta-macos.dmg), drag **ChromaSDR** to **Applications**, then eject the disk. Launch ChromaSDR from Applications.

The beta uses an ad hoc signature and has no Apple notarization. See [signing and Gatekeeper](docs/release.md#signing-and-gatekeeper) if macOS blocks the app. For a local radio, install the [driver for your device](docs/hardware-setup.md).

## Build and run

Use macOS 14 or later with Apple Swift 6.4 from Command Line Tools or Xcode 27.

```sh
git clone https://github.com/moltocantabile/ChromaSDR.git
cd ChromaSDR
scripts/build-app.sh
open dist/ChromaSDR.app
```

The script builds a release app, signs it locally and checks that all seven included feature packs load. For development, `swift run ChromaSDR` starts the same workspace with the packs linked into the executable. See [packaging and signing](docs/release.md) for distribution.

## Listen to a station

1. Connect your receiver and press **⌘R** to refresh the device list. For a remote radio or a SoapySDR driver, choose **Connect Radio…**.
2. Select **WFM** for broadcast FM. Press **⌘F**, enter a local station frequency in MHz and press Return. For example, `97.5` and `97500 kHz` tune the same frequency.
3. Press **Space** to start receiving. Turn on **Audio** to listen. Click the spectrum to move the receiver center, or Option-click to tune a channel inside the current span.
4. Choose **Capture I/Q** to save the full span or **Record WAV** for the selected channel’s audio. Stop the recording, then press **⇧⌘O** to [browse and replay it](docs/recordings-browser.md). Use **⌘O** for a file elsewhere.

## Try it without a radio

From a [checkout of this repository](#build-and-run) with [uv](https://docs.astral.sh/uv/) installed, run this command. It generates a synthetic paging signal on your Mac and prints the address of a local rtl_tcp server.

```sh
uv run --python 3.12 scripts/rds-gui-replay.py --pocsag 1200 --port 0
```

In **Connect Radio…**, select **rtl_tcp** and enter the printed host and port. Set **152.840 MHz**, **2.048 MS/s** and **0 ppm**. Start receiving in **FM**, then open **Decoders → POCSAG**, select **1,200 baud** and enable decoding. Look for a tone call, `12345` and `CHROMA SDR`. Disconnect and press Control-C in Terminal to stop the server.

![The POCSAG decoder at 1,200 baud showing CHROMA SDR, 12345 and a tone-only call](docs/screenshots/paging.png)

For a recorded broadcast, try the [FM stereo and RDS replay](docs/operating.md#broadcast-fm-and-rds).

## Choose a radio

| Source | How to connect | What you can do |
| --- | --- | --- |
| [RTL-SDR](docs/hardware-setup.md#rtl-sdr) | USB with `librtlsdr` | Receive, choose a tuner or direct input, inspect gain and PLL readback where available |
| [Pluto-compatible](docs/hardware-setup.md#pluto-compatible-sdr) | USB with libiio 1.x | Receive, transmit I/Q and monitor RX and TX in paired panes |
| [SoapySDR](docs/hardware-setup.md#soapysdr) | SoapySDR 0.8 and a device module | Select channels, antennas and rates reported by the driver. Use TX where supported |
| [rtl_tcp or SpyServer](docs/hardware-setup.md#remote-rtl_tcp-and-spyserver) | Server address and port | Receive over the network |
| [Recordings](docs/interchange-validation.md) | Open a native I/Q recording, SigMF, WAV-IQ or audio WAV | Listen, seek and inspect saved signals |

## Work with signals

- [Receiver workspace](docs/receiver-workspace.md) covers multiple radios, two VFOs on one stream, bookmarks, scans, squelch, filters and audio routing.
- [Spectrum controls](docs/spectrum-interaction.md) explain zoom, markers and reference traces. [Activity Atlas](docs/receiver-workspace.md#inspect) compares saved spectra.
- [Decoders](docs/operating.md#packet-decoding-and-motion-clips) include AX.25/APRS, POCSAG, Morse, DTMF and [SSTV images](docs/sstv-pd120.md). [Traffic](docs/receiver-workspace.md#traffic-and-airband) shows ADS-B, UAT and AIS. The I/Q player can inspect [legacy Wi-Fi beacons and probes](docs/ofdm-channelization-design.md).
- [Automation](docs/operating.md#local-automation) covers Hamlib, the local HTTP API and the [Python console](docs/scripting.md).

## Settings and plugins

Open **ChromaSDR → Settings…** with **⌘,**. **General** sets the theme and defaults for new panes. **Plugins** manages Channels, Satellite, Analysis, Traffic, Python, Control and RTL Oscillator. All seven packs start enabled.

Choose **Core Only** and restart to keep the basic receiver, recordings and I/Q transmitter controls. To add a native tool, choose **Plugins → Install Plugin…**. The [plugin guide](docs/plugins.md) walks through installing Peak Meter, removing tools and restoring an included pack.

<p align="center">
  <img src="docs/screenshots/plugins.png" width="480" alt="Settings showing all seven feature packs enabled and the Install Plugin button">
</p>

[Develop a plugin](docs/plugin-development.md) to build a native spectrum tool from Peak Meter, add a Swift feature pack or connect a new radio driver.

## Transmit

A pane starts in **Receiver** mode with transmission off. Choose **Transmitter**, select a device and use **Preview** to inspect a signal before sending. Review the frequency, output path, gain and duration, and transmit only where authorized. A Python script can start a transmission.

[Transmitter controls](docs/duplex-ui.md) cover waveforms, file replay, continuous operation and timed bursts. The experimental [RTL Oscillator](docs/duplex-ui.md#rtl-oscillator) device keys leakage from an R820T/2 tuner. Its [325 MHz text mode](docs/325mhz.md) can key the local oscillator and a nearby clock line together. A separate receiver synchronizes from the in-band signal and displays messages that pass CRC-16. The [bench test](docs/325mhz.md#live-measurements) recovered ten consecutive messages at 250 ms per symbol. Power and range are uncalibrated.

## Development

```sh
swift build
swift run ChromaSDRTests
swift run -c release ChromaSDRTests
```

See [testing](docs/testing.md) for replay fixtures, UI checks and optional hardware tests. The [feature coverage report](docs/feature-coverage.md) and [validation log](docs/validation.md) distinguish software tests from live measurements.

The [release guide](docs/release.md#publish-with-github-actions) explains version tags, archive checks and publication.

For a contribution, start with the [architecture](docs/architecture.md), [open feature gaps](docs/feature-gaps.md) and [engineering guide](AGENTS.md). [Report an issue](https://github.com/moltocantabile/ChromaSDR/issues) with the steps to reproduce it, your macOS version and the radio and driver involved. Remove serial numbers, private paths and tokens from logs before sharing them.

## License

ChromaSDR uses the [GNU General Public License, version 3](LICENSE). The bundled SGP4 implementation has its own [notice](Sources/CSGP4/NOTICE) and [license](Sources/CSGP4/LICENSE).
