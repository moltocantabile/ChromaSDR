# Feature coverage

On December 24, 2026 the release matrix passed 1,161 distinct Swift cases
on macOS 27.3.1 (arm64) with Swift 6.4.4. The 1,135 default and UI tests
included the external Hamlib client and the Activity Atlas regression.
Another 22 covered replay and interchange. Three cases tested live radio
controls and one ran two receivers together for 60 seconds. All auxiliary
audio, oscillator, analysis, recording and stress checks passed.

## Repeat the checks

Run these commands from the repository root on a Mac with a desktop session.
See [Testing](testing.md) for dependencies and the individual replay commands.
The matrix records the commands, binary hashes and test names in its log
directory. Set `CHROMASDR_HAMLIB_RIGCTL` to an executable `rigctl` path to
include the external client when it is outside your search path.

```sh
swift build -c release
Examples/PeakMeter/build.sh
CHROMASDR_TOOL_FIXTURE="$PWD/dist/PeakMeter.bundle" \
  scripts/test-matrix.sh --bin-dir .build/release --logs dist/validation
```

With both an RTL-SDR and a Pluto connected, append `--hardware 60` to
the last command to include the four hardware cases and live recording checks.

## What ran

| Area | Method and observations |
| --- | --- |
| Settings and extension loading | Opened General and Plugins on the desktop and checked all seven packs enabled. Automated cases exercised core-only persistence, missing and incompatible packs, and installation, opening and removal of the signed Peak Meter tool in isolation. |
| Receiver and display | Used a local rtl_tcp server streaming recorded I/Q at 2.048 MS/s. Verified live analysis, setting and clearing a reference, filter and I/Q controls, zoom, pan and reset. Offscreen checks covered spectrum clicks and drags, numeric entry, receiver focus, resizing, scanner control and dual VFO state. |
| Live receivers | Tuned both radios independently, then streamed WFM concurrently for 60 seconds. Both streams reported zero indexed gaps and zero drops. A separate two-cycle recording check verified all four files and accounted for all 16,580,608 samples. |
| Connections and recording | Exercised SpyServer, rtl_tcp and SoapySDR fixtures, including bad selections, retunes, failures and disconnects. The simulator recorded and verified four files across two sessions and two cycles with no reported gaps or drops. |
| Playback and formats | Used the native file picker on a 20-second I/Q recording centered at 103.7175 MHz. Paused, tuned, changed WFM audio options, sought, rewound, centered and closed playback. Tested empty and damaged libraries and replayed WAV and I/Q offscreen. Independent readers checked three SigMF formats and two WAV formats. PCM16 round-trip changed three of 262,150 words at the negative endpoint. |
| Audio and decoders | Ran mono, stereo, WFM stereo and UDP audio probes. Cambridge replay recovered three stations and counted 81,720 RDS groups with zero errors over two hours of replayed samples. WA8LMF audio, NO-84 satellite I/Q and three SSTV replays passed. NO-84 matched all eight Dire Wolf frames. Synthetic cases included Morse, DTMF, POCSAG, APRS and OFDM. |
| Channels and Satellite | Exercised grouping, import validation, recall, scanning, dwell, skip and manual override. Checked SGP4 and Doppler against reference vectors and receiver tracking against simulated input. |
| Analysis and Traffic | Three radar replays yielded 16 verified clips and four quiet windows. Tested occupancy, energy and interference metrics, ADS-B and UAT decoding, plus aviation Beast TCP and AIS UDP output on loopback. |
| Python and Control | Exercised commands, worker errors, cancellation and shutdown. Tested listener controls offscreen and protocol errors on loopback. External Hamlib read and retuned a simulated VFO. |
| Transmission and RTL Oscillator | Used simulated streams and driver fixtures to test device ownership, signal generation, preview, timed bursts, scripted sends, cancellation, failed writes and shutdown. Exercised the oscillator panel offscreen, PLL selection, frame acquisition, CRC rejection and the three oscillator analysis self-tests. |

## Desktop regression check

With an empty history, open **Analysis → Activity Atlas** in a receiver
pane. Verify that **No Traces** appears, dismiss with **Done**, and reopen
the sheet during reception. Check that the spectrum still updates after
dismissal. The initial desktop build froze twice during presentation,
including once with the local rtl_tcp stream. A process sample showed a
SwiftUI layout cycle. The offscreen open and dismiss test also passed on
that build, so the desktop step matters.

After moving sheet presentation to the receiver pane and simplifying the
empty and error states, the rebuilt signed app passed this check both idle
and receiving. To repeat the streaming check, run
`uv run --script scripts/rds-gui-replay.py --pocsag 1200` and connect
**rtl_tcp** to the displayed loopback address at 152.84 MHz and 2.048 MS/s.
Turn **Save History** on for a few seconds, then off. Four traces appeared
in this run. Selecting **Use as Reference** displayed the saved center
and span in Analysis. Clearing the reference and stopping reception also
worked. The new offscreen case passed separately.

## Limits

The hardware matrix covers reception. The [325 MHz trials](325mhz.md)
report separate live transmissions. The [validation notes](validation.md)
give receiver measurements. Audio checks covered rendered samples and
transport, leaving speaker sound quality unassessed. Plugin installation
tests used an isolated store to preserve the local installation.
