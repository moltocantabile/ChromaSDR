# Testing

ChromaSDR uses a standalone Swift test executable. Run both configurations from the project root.

```bash
swift run ChromaSDRTests
swift run -c release ChromaSDRTests
```

Tests are grouped by module in `Sources/ChromaSDRTests`. Each group returns an array of named asynchronous test cases. The runner prints every result and exits nonzero on any failure.

Register new suites in `Sources/ChromaSDRTests/Main.swift`. See the [handoff](HANDOFF.md#verification-evidence) for the current test results.

## Reproduce the CI checks

[Verify ChromaSDR](../.github/workflows/verify.yml) runs on branch pushes, pull requests and manual dispatch. The Xcode 27 runner uses CPython 3.13. To repeat its tests and build the app locally, put a framework or shared-library build of Python on your path and run the following commands.

```sh
scripts/verify.sh --ci
scripts/build-app.sh
plutil -lint dist/ChromaSDR.app/Contents/Info.plist
```

The first command checks shell syntax, compiles Python helpers, locates the CPython library, builds Peak Meter and runs the debug and release tests. It also runs a simulator probe and a short two-session stress test. For the debug suite alone, use `scripts/verify.sh`. The [full matrix](#full-test-matrix) adds offscreen UI and recorded signals. See [feature coverage](feature-coverage.md) for observed results.

After the tests, CI rehearses [release packaging](release.md) using a local version tag inside its disposable checkout. It mounts the guided DMG read-only, validates the Finder layout and copies the app into a temporary Applications folder. After ejecting the image it verifies the signature and loads all seven packs from that copy. The runner has read-only repository access. The rehearsal leaves remote tags and GitHub Releases untouched.

The libiio test binds the actual driver symbols when the framework or dylib is present. On a clean Mac it checks that the missing-driver error lists the search paths. Set `LIBIIO_PATH` to an absolute path to require a particular installation. A missing or incompatible driver at that path fails the test. Neither check opens a radio.

## Feature packs and waterfall

```sh
scripts/build-app.sh
dist/ChromaSDR.app/Contents/MacOS/ChromaSDR --check-packs
Examples/PeakMeter/build.sh
CHROMASDR_TOOL_FIXTURE="$PWD/dist/PeakMeter.bundle" CHROMASDR_TEST_FILTER='feature packs' .build/release/ChromaSDRTests
CHROMASDR_TEST_FILTER='fundamental text' .build/release/ChromaSDRTests
CHROMASDR_TEST_FILTER='325 MHz text' .build/release/ChromaSDRTests
CHROMASDR_TEST_FILTER=waterfall .build/release/ChromaSDRTests
uv run --python 3.12 --with numpy python -B scripts/rtl_lo_direct.py --self-test
```

Use only an example you built yourself for the fixture. The test installs a managed copy, opens its native code, replaces the copy with invalid data and checks that reopening fails. In **Settings → Plugins**, install the example, check live peak readings under **Plugins**, remove it and verify the source still exists. Also remove and reinstall an included pack.

The fundamental tests check eight centers across the PLL divider ranges and inject raw 915 MHz I/Q with drift and a stronger stationary interferer. The [325 MHz tests](325mhz.md) feed raw I/Q with drift and no pilot to the keyed clock decoder, and inject drifting phase after the tone bank for the fixed reference decoder. They cover consecutive messages, timing offsets, missing symbols, invalid CRC, a missing pilot and stream discontinuity. For the [live check](hardware-setup.md#send-and-receive-fundamental-text), leave a separate compatible receiver listening across sends, record every attempted frame and count only exact CRC-verified recoveries. Compare each symbol duration separately.

The bundle check opens every expected module independently of saved preferences. Select **Core Only**, restart and test tuning, capture and playback. Select **Enable All**, restart and check each tool. Test the receiver with 2,048 and 8,192 bins, then return to 2,048. Check zoom, a center marker and the newest row after changing the range. To compare memory use, keep the window size, display, device, radio settings and accessibility client constant. Record macOS physical footprint separately from process RSS and launch peaks.

## Receiver and traffic checks

Build with `swift build -c release`. The following filters exercise the new workflows with fixture devices. The offscreen UI tests need a graphical session.

```sh
for group in 'RF input' SoapySDR workspace 'channel scanner' 'channel schedule' satellite aviation 'AIS ' 'traffic output' 'SSTV PD120'; do
  CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER="$group" .build/release/ChromaSDRTests || exit 1
done
```

Use `CHROMASDR_ADSB_IQ_TEST` for the original unsigned [modes1.bin](https://github.com/antirez/dump1090/blob/master/testfiles/modes1.bin) at 2 MS/s. Use `CHROMASDR_AIS_IQ_TEST` for the 12-second, signed 8-bit, 192 kS/s [Helsinki test vector](validation.md#traffic-reception) after dual-channel remodulation. Use `CHROMASDR_UAT_IQ_TEST` for the [978 MHz remodulated downlinks](validation.md#traffic-and-tracking-fixtures) with their SigMF metadata. The [PD120 guide](sstv-pd120.md) describes the input pairs for `CHROMASDR_PD120_AUDIO_DIR`. The files stay outside the package. The tests also include generated waveforms that need no files.

To verify a live sampling-path change in one session, run the first command on a native RTL with a wired Q input. Run the second command separately with the [SoapySDR runtime](hardware-setup.md#soapysdr) and matching plugin.

```sh
.build/release/ChromaSDRProbe --device rtlsdr --input auto-q --frequency 7000000 --retune 97400000 --frames 12 --seconds 5
.build/release/ChromaSDRProbe --soapy driver=rtlsdr --frequency 97400000 --retune 100000000 --frames 12 --seconds 5
```

## Full test matrix

Use a graphical macOS session with Swift, `uv`, and the system audio conversion tools. Run one of the following from the repository root.

```sh
scripts/test-matrix.sh
scripts/test-matrix.sh --bin-dir .build/release --hardware 30
```

The first command builds release once. The second reuses an existing build and adds both radios. The directory must contain `ChromaSDRTests`, `ChromaSDRControlCLI`, `ChromaSDRAudioProbe` and `ChromaSDRStress` from the same build. Hardware checks also need `ChromaSDRProbe`.

Both commands run the default and offscreen suites together, the two-hour accelerated RDS replay, recorded signal and interchange tests, the offline OTA and [RTL oscillator](hardware-setup.md#check-the-rtl-tuner-oscillator) detector self-tests and a two-session simulator recording stress test. Four audio checks cover mono and stereo tones, stereo WFM pilot lock and UDP loopback. Each runs in a separate temporary directory, leaves `dist/audio-probe.wav` intact and keeps the speakers off.

Each run creates a directory under `dist/validation/` or the parent supplied with `--logs DIR`. It saves executable hashes, commands, Swift case names and per-stage output with separate stderr logs. A missing fixture, failed command, absent result or duplicate case makes the run fail. The first stage requires at least the 871 default cases from `4101420` plus eight offscreen UI cases. The matrix checks independent readbacks for all five interchange formats and verifies the probe reports. Later stages still run so that one broken fixture does not hide unrelated failures. The distinct Swift total excludes the independent Python checks, probes and stress programs.

The replay scripts download original fixtures into temporary directories unless the following variables point to local copies. The same checksums and decoding tests apply. The first `uv` run can also download Python and its pinned packages.

| Variable | Local source |
|---|---|
| `CHROMASDR_RDS_CAMBRIDGE_IQ` | Cambridge `iq-fm-96M-240k.dat` |
| `CHROMASDR_RDS_CAMBRIDGE_WIDEBAND_IQ` | Cambridge `iq-fm-97M-3.6M.dat` |
| `CHROMASDR_AX25_ISO` | WA8LMF `TNC_Test_2.iso` |
| `CHROMASDR_NO84_ZIP` | SDRangel `no84.zip` satellite I/Q recording |
| `CHROMASDR_SSTV_ORIGINALS` | Directory of seven [Robot 36 originals](sstv-validation.md) |
| `CHROMASDR_MOTION_RADAR_DIR` | Directory containing the three pinned radar CSV files |

With `--hardware SECONDS` (1–86,400), free both radios before starting. The matrix probes both receivers in parallel, checks hardware controls, receives simultaneous WFM for that duration and runs two cycles of recording and reopening files from both radios. Set `CHROMASDR_SOAK_MODE=fm` for FM. To send one physical burst, use the separate [Transmitter controls](duplex-ui.md).

The matrix uses Hamlib’s `rigctl` from `PATH` or `CHROMASDR_HAMLIB_RIGCTL` and reports a skip if neither is available. The [Hamlib integration](receiver-workspace.md#hamlib-control) launches a client against a temporary local test server. It checks returned values on fresh connections, all nine mode tokens, VFO selection, frequency and squelch. It leaves running app sessions untouched.

```sh
CHROMASDR_HAMLIB_RIGCTL="$(command -v rigctl)" CHROMASDR_TEST_FILTER=rigctl swift run ChromaSDRTests
```

## Focused tests

Run a focused subset with a case-insensitive name filter:

```bash
CHROMASDR_TEST_FILTER=pluto swift run ChromaSDRTests
CHROMASDR_TEST_FILTER=rtl_tcp swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='control API' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER=rigctl swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='receiver frequency fields' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='receiver gain and clip' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='trigger clip' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='spectrum receiver pace' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='audio output' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='frequency manager' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='recording library' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER=spectrum swift run ChromaSDRTests
```

The runner exits with status 2 when no test matches the filter. Filters match substrings, so a case can appear in several runs. Keep the totals separate.

The [receiver](receiver-workspace.md) tests cover center, VFO, gain and clip entry. Frequency Manager cases cover offset bookmarks, rate changes with two channels and independent NFM settings. [Spectrum](spectrum-interaction.md) cases check cursor power, signed marker differences, timed maxima, reference compatibility, zoom, pan, scaling, device changes and isolated display updates. The shader test compiles the render passes when Metal is available. The [recording library](recordings-browser.md) tests use temporary datasets to check sorting, filtering, damaged sidecars and player selection.

The [performance guide](performance.md) gives the two-slice benchmark and resampler comparison. Audio checks include delayed completion callbacks, a stalled renderer and long WFM blocks at 225,001 and 240,000 S/s.

The [clip tests](receiver-workspace.md#record) check both trimmed edges, uneven blocks, indexed and unindexed samples, gaps and saved data. The [pace tests](receiver-workspace.md#inspect) replay measured Pluto intervals and check startup, warning recovery, resets and sources without hardware warnings.

## Transmitter

`CHROMASDR_TEST_FILTER='TX signal' .build/release/ChromaSDRTests` checks modulation, message timing, peak limits, replay, encoded images and station metadata. Use `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER=duplex .build/release/ChromaSDRTests` for pane controls, microphone interruption and TX lifecycle tests with developer fixtures.

Run the [live streaming test](validation.md#reproducing-the-live-stream-check) separately to exercise the Pluto transmitter. The full test matrix clears inherited streaming variables so its radio stages have predictable ownership.

## Recorded signals and live radios

The default tests use local fixtures and simulators. The opt-in commands below run different checks.

| Command | What it checks |
|---|---|
| `scripts/rds-broadcast.sh --wideband` | Two Cambridge broadcast recordings, complete RDS groups, station names and IDs, RadioText, traffic flags and tuning across three stations. |
| `uv run --python 3.12 scripts/rds-gui-replay.py` | [Manual app check](wfm-stereo-rds-design.md#paced-rtl_tcp-replay) with a local rtl_tcp server. Receive the 96 MHz recording, tune to blank I/Q at 97.5 MHz and return to check that the metadata clears and comes back. |
| `CHROMASDR_RDS_SUSTAINED=1 scripts/rds-broadcast.sh --wideband` | Both Cambridge checks plus two hours of accelerated signal time from a repeated 20 s multiplex with a +1 kHz tuning offset. Checks each repeat for fresh metadata and 227 new groups. |
| `CHROMASDR_TEST_FILTER='receiver hides stale' swift run -c release ChromaSDRTests` | Offline regression for [paused stream retunes](wfm-stereo-rds-design.md#paced-rtl_tcp-replay), delayed snapshots, VFO selection, sample-rate changes and RDS reacquisition. |
| `scripts/ax25-broadcast.sh` | Five [WA8LMF tracks](ax25-validation.md) with AX.25 FCS and packet counts, structured APRS reports, track 3 remodulated to I/Q and nine recorded DTMF cues. Pass a local `TNC_Test_2.iso` path to skip the 254 MB download. |
| `scripts/ax25-iq.sh` | Decode AX.25 from the SDRangel NO-84 satellite recording. Pass a local `no84.zip` path to skip the download. |
| `uv run --python 3.12 scripts/rds-gui-replay.py --no84 /path/to/no84.wav --port 0` | [Recorded packets](ax25-validation.md#no-84-satellite-iq) on loopback rtl_tcp at 145.825 MHz. Use FM with AX.25 enabled. |
| `uv run --python 3.12 scripts/rds-gui-replay.py --pocsag 1200 --port 0` | [Synthetic pager calls](pocsag-validation.md) on loopback rtl_tcp at 152.840 MHz. Use FM with POCSAG set to the requested baud rate. |
| `scripts/sstv-replay.sh` | [Robot 36 replay](sstv-validation.md) of ISS and ARISSat-1 receiver audio, an incomplete capture and a generated chart. Checks reference images and writes the two received PNGs. Pass a directory of originals to skip the 5.35 MB download. |
| `scripts/motion-replay.sh` | Three [radar recordings](motion-validation.md) totaling 2.1 MB with 16 optically checked trigger times, four near-rest controls and sample-exact native I/Q file replay. |
| `uv run --no-cache --python 3.12 scripts/interchange-replay.py` | [I/Q file exchange](interchange-validation.md) with the SigMF reference library and libsndfile. Generates five recordings, verifies streaming and seek boundaries, then reads back the exported files independently. |
| `CHROMASDR_TEST_FILTER='radio soak' swift run -c release ChromaSDRTests` | Simultaneous reception using simulators, staggered startup, stall detection and cleanup after a failed start when `CHROMASDR_SOAK_SECONDS` is unset. |
| `CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='RTL oscillator' swift run -c release ChromaSDRTests` | Check the frame format, PLL calculations, cancellation, cleanup and UI preview. Run `uv run --python 3.12 --with numpy python -B scripts/rtl-lo-check.py --self-test` for the independent Python decoder. For the one-byte clock-reference experiment run `uv run --python 3.12 --with numpy python -B scripts/rtl_lo_fundamental.py --self-test`. These commands use fixtures. |
| `CHROMASDR_TEST_FILTER='RTL async' swift run -c release ChromaSDRTests` | Fake-driver tests cover [stale data](validation.md#rtl-sdr-sample-repetition), [retuning and FIFO resets](validation.md#retune-boundaries), cancellation, invalid blocks and synchronous fallback. |
| `CHROMASDR_TEST_FILTER='pluto' swift run -c release ChromaSDRTests` | Includes RX queue bounds, a blocked RX copy during shutdown and multiple callers waiting for one TX-off report. |
| `CHROMASDR_TEST_FILTER='duplex probe' swift run -c release ChromaSDRTests` | Probe arguments, device identity and shutdown failure handling using test doubles. |
| `CHROMASDR_TEST_FILTER='duplex lab' swift run -c release ChromaSDRTests` | [Transmitter](duplex-ui.md) profiles, USB discovery, direct send, waveform generation, local tone comparison and shutdown with fixture devices. |
| `uv run --python 3.12 scripts/verify-ota-iq.py --self-test` | [Offline tone detection](hardware-setup.md#check-a-saved-rtl-sdr-burst) with short tone fixtures and controls for noise, transients, persistent signals and stale data. |

For a local copy of the three pinned radar CSVs, run `CHROMASDR_MOTION_RADAR_DIR=/path/to/radar CHROMASDR_TEST_FILTER='motion radar replay' swift run -c release ChromaSDRTests`. The [broadcast replay guide](wfm-stereo-rds-design.md#reproduce-the-broadcast-checks) covers RDS downloads, pinned SHA-256 checks and local file paths.

For a wall-clock test, connect one RTL-SDR and one Pluto, release both from other applications and run the [sustained reception test](multi-device-design.md#sustained-reception). Set `CHROMASDR_SOAK_SECONDS=15` for a short check or `7200` for two hours. The default mode is FM. Set `CHROMASDR_SOAK_MODE=wfm` to monitor pilot lock and RDS groups on both devices. The test measures delivery through the host queues. Receiving a valid station ID depends on the available signal.

For physical Pluto transmit tests, use the [preflight and one-shot burst commands](hardware-setup.md#transmitter) with the matching setup and attenuation. Add `--monitor-rx --serial SERIAL` to both actions for the [monitored shutdown regression](validation.md#rx-monitor-shutdown-regression). The [OTA validation script](hardware-setup.md#ota-validation) uses the discovered Pluto serial for one direct burst.

## Control API and UI

The default Control API tests import `ChromaSDRApp` and exercise the workspace without launching a window. SwiftPM builds `ChromaSDRControlCLI` alongside the test runner. The tests run that executable and `/usr/bin/curl` against a local listener, with hardware discovery disabled and recordings confined to a temporary directory. No saved token or running app is required.

To exercise the CLI on physical receivers, close other sessions using the selected radios and connect one device of each requested type. Run the matching command.

```bash
CHROMASDR_CONTROL_HARDWARE=rtlsdr CHROMASDR_TEST_FILTER='control API hardware' swift run -c release ChromaSDRTests
CHROMASDR_CONTROL_HARDWARE=pluto CHROMASDR_TEST_FILTER='control API hardware' swift run -c release ChromaSDRTests
CHROMASDR_CONTROL_HARDWARE=both CHROMASDR_TEST_FILTER='control API hardware' swift run -c release ChromaSDRTests
```

These opt-in receiver tests compare device readback with the programmed LO and requested sample rate. They require exact RTL-SDR values and allow the [observed Pluto rounding](validation.md#lo-trim-and-device-rounding) of up to 2 Hz for LO and 1 Hz for sample rate. They check the spectrum and advancing sample count after each change and require an unchanged LO for VFO-only tuning. The `both` option also checks two live panes at once. A missing or ambiguous device fails the test.

On a Mac with a graphical session, run the native UI checks separately.

```bash
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='control API UI' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='receiver UI' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='spectrum UI' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='recording UI' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='duplex lab UI' swift run ChromaSDRTests
```

These five filters run ten cases in offscreen AppKit windows without requiring macOS Accessibility permission. The Control API case edits the port and toggles the listener. Five receiver cases and a spectrum case exercise [layout, empty panes, keyboard focus, numeric entry, scan results, SSTV and Metal events](recording-ui-validation.md). Two recording cases cover library accessibility, simulator capture and playback. The transmitter case opens its controls without sending a burst.

For the packaged app, run the following from the repository root in a graphical session. The invoking process must already have macOS Accessibility permission. The script checks that permission without prompting.

```bash
scripts/build-app.sh
swift scripts/control-ui-smoke.swift --run
```

The script launches a fresh instance of `dist/ChromaSDR.app`, opens Local Control API, checks port validation and automatic binding, and verifies that the token stays masked. It expects HTTP 401 from an unauthenticated request and a refused connection after disabling the listener. The check leaves the receiver stopped and closes only the instance it launched.

## Required coverage

- FFT frequency mapping, tone level, DC/noise handling, and resolution bandwidth.
- Demodulation modes, squelch, decimation, and state continuity.
- Simulator streaming, configuration, normalization, and shutdown.
- Frequency parsing, signal detection, adaptive scan behavior, and scan restoration.
- Bookmark and IQ round trips, same-length corruption, gaps, finalization collisions, triggered clips, WAV timing and activity retention.
- Energy detection, interference classification, and channel occupancy.
- Embedded Python runtime loading, context injection, exceptions, command round-trips, and concurrency.
- Bounded IQ playback, seek, rate, pause/cancel, EOF, and corrupt recording handling.
- OFDM cyclic-prefix framing, FFT, pilot equalization, common-phase and [sampling clock tracking](validation.md#sampling-clock-trials), soft demapping, disjoint OFDMA allocations and synthetic 802.11a/g frames at eight rates.
- Robot 36 SSTV VIS/parity, clock and frequency drift, erased syncs, fading, noise, chroma order, full-frame assembly, chunk invariance, reacquisition, split FM I/Q and exported PNG pixels.
- Duplex settings, waveform limits, direct send, concurrent calls and idempotent TX-off.
- Audio high/low/notch response, AGC, impulse blanking, chunk invariance, and default passthrough.
- I/Q swap/inversion/balance/phase/DC correction and discontinuity/config-reset behavior.
- Spectrum window/averaging/detector controls and signal entropy/flatness/crest/occupied-bandwidth formulas.
- AudioOutput routing/backpressure/completion, CoreAudio device fallback, WAV recording/playback, limiter, SAM, and scan coverage.
- NFM CTCSS/DCS, spectrum viewport/scale, frequency-list migration/import policy, SigMF/WAV-IQ, and SpyServer protocol/barrier behavior.
- WFM stereo/RDS, VFO translation/bank/capacity, receiver-processor routing, stereo audio plumbing, DSB, UDP audio, and bias-tee cleanup.
- Control API parsing, authentication, fixed and automatic ports, active pane routing, CLI selection of VFO slices, live simulator retuning, readback and spectrum freshness, WAV finalization and receive-only rigctl.
- AX.25/HDLC/CRC, decoder registry scheduling, motion detection/clips, and cross-feature integration.
- Remote rtl_tcp codec/parser, loopback configuration/update/restart, disconnect, and refusal.
- libiio error-pointer boundaries and Pluto TX codec/preflight/kill/watchdog/lease fault injection.

The default test suite runs without a physical SDR. The [validation log](validation.md) records live hardware checks.
