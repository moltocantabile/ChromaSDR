# AX.25 and APRS recording replay

## NO-84 satellite I/Q

Run `scripts/ax25-iq.sh` or `scripts/ax25-iq.sh /path/to/no84.zip`. The script verifies [SDRangel’s NO-84 example](https://www.sdrangel.org/iq-files/) and extracts one stereo WAV into a temporary directory. The normal test suite does not download data. To keep a local copy for the player, run these commands from the repository root.

```sh
curl -fSs https://www.sdrangel.org/iq/no84.zip -o /tmp/no84.zip
scripts/ax25-iq.sh /tmp/no84.zip && tar -xOf /tmp/no84.zip no84.2021-12-15T22_38_34_739.wav > /tmp/no84.wav
```

Press **⌘O**, open `/tmp/no84.wav`, select **AX.25**, then **press Play** or Space. Switching decoders rewinds and pauses playback. The recording contains 1,223,784 complex PCM16 frames at 24 kS/s, centered on 145.825 MHz. Its embedded [SDRangel auxi header](https://github.com/f4exb/sdrangel/blob/master/sdrbase/dsp/wavfilerecord.h) supplies the center frequency without a JSON file. The AX.25 decoder uses narrow FM at the recording center, independently of the speaker settings and playback speed. Seeking clears the count and packet history. The panel retains the latest 64 packets.

The original 50.991-second file yielded **eight FCS-valid packets**. The release test feeds the original samples in 2,048-frame chunks to both the I/Q player decoder and the receiver’s FM signal path with the AX.25 registry enabled. It waits for registry work between chunks, checks the ordered SHA-256 hashes of all eight frames without FCS and compares parsed APRS reports. Decoder throughput under live scheduling is tested separately. The GUI check switched to 4×, reached eight packets at EOF and cleared the count on rewind.

The third packet is a standalone [APRS telemetry report](https://www.aprs.org/doc/APRS101.PDF#page=78) with sequence 23, analog channels 810, 341, 667, 710 and 385, and digital bits `00011000`. ChromaSDR displays the raw three-digit values used by PSAT. It also accepts MIC sequence tags and optional trailing comments. Mic-E status telemetry keeps its 0–255 range. Packet rows and VoiceOver escape embedded controls such as `\x1E` and `\r`. The original AX.25 frame and information bytes are unchanged.

### Independent reference

The following independent FM demodulator applies a 6.5 kHz low-pass filter and converts to 48 kHz before phase differencing. Dire Wolf 1.8.1 with bit repair disabled recovered eight frames at approximately 8.13, 10.36, 12.65, 19.16, 21.36, 22.76, 25.62 and 35.15 seconds. Omitting the channel filter yielded five. Compare the hex rows of each frame to the ordered hashes in `AX25Tests.swift`, as described under Independent comparison below.

```sh
uv run --python 3.12 --with numpy==2.5.5 --with scipy==1.18.1 python - <<'PY'
import wave
import numpy as np
from scipy import signal
from scipy.io import wavfile
with wave.open('/tmp/no84.wav') as source:
    raw = source.readframes(source.getnframes())
iq = np.frombuffer(raw, '<i2').astype(np.float32).view(np.complex64) / 32768
iq = signal.fftconvolve(iq, signal.firwin(127, 6500, fs=24000), mode='same')
iq = signal.resample_poly(iq, 2, 1)
fm = np.angle(iq[1:] * iq[:-1].conj())
wavfile.write('/tmp/no84-audio.wav', 48000, np.round(fm * 9500).astype('<i2'))
PY
atest -h -F 0 -P E+ /tmp/no84-audio.wav
```

### Paced rtl_tcp GUI check

Run `uv run --python 3.12 scripts/rds-gui-replay.py --no84 /tmp/no84.wav`. In **Remote → rtl_tcp**, connect to the displayed loopback endpoint, set **145.825 MHz**, **2,048,000 samples/s**, **0 ppm**, select **FM** and enable **AX.25** under Decoders. The server resamples seconds 6–14 to unsigned 8-bit I/Q. Each eight-second loop contains two position reports and one telemetry report. Retuning to 97.5 MHz serves blank samples. Ctrl-C stops the server.

## WA8LMF audio

Run `scripts/ax25-broadcast.sh` on macOS to replay the first five tracks of [WA8LMF's TNC Test 2.0 disc](http://wa8lmf.net/TNCtest/). To use a local copy, run `scripts/ax25-broadcast.sh /path/to/TNC_Test_2.iso`. Regular package tests use synthetic fixtures and never fetch the recordings.

The publisher serves the [253,849,600-byte disc image](http://wa8lmf.net/TNCtest/TNC_Test_2.iso) over HTTP. The script checks SHA-256 `28a115891ba94aa9df9fe00abfe17dde190804f2013647c118b38225fc69e09c` before reading the archive. It extracts the audio without mounting the image, converts the left channel with macOS `afconvert` to 48 kHz mono PCM16 with dither off, and removes the temporary files on exit. No recordings or decoded traffic are included in this repository.

The release test executable reads each WAV through `WAVPlaybackReader` and passes every chunk to a fresh `AX25DecoderTask` for that track. It checks the sample count, packet FCS, distinct frame count, typed APRS totals and independently decoded packet hashes. The anchors cover a status report on both traffic tracks and Mic-E reports on the repeated and mobile tracks.

A second test independently FM-modulates the first eight seconds of track 3 at 192 kS/s and feeds the resulting I/Q through the receiver. On one VFO the registry recovers DTMF digit 3 and a Mic-E beacon with course 67° and altitude 310 m. This is generated I/Q from recorded audio. The satellite test above uses original recorded I/Q. Neither measures local RF sensitivity.

For a looping Mic-E GUI check, use a verified local disc image and the same rtl_tcp settings above with **144.390 MHz**.

```sh
tar -xOf /path/to/TNC_Test_2.iso 'Audio-Tracks/03*.flac' > /tmp/track3.flac
afconvert /tmp/track3.flac /tmp/track3.wav -f WAVE -d LEI16@48000 -c 1 -m 0 --dither 0
uv run --python 3.12 scripts/rds-gui-replay.py --wa8lmf /tmp/track3.wav
```

For finite audio ending exactly at the first complete closing flag, drain the 80-sample detector window by feeding 40 silent samples once before `finish()`. Include any returned packets. This preserves the last decision when there is no recorded tail. A missing final bit still fails framing. The disc tracks already include trailing audio and need no padding.

```swift
packets += decoder.process(AudioBuffer(samples: [Float](repeating: 0, count: 40), sampleRate: 48_000))
decoder.finish()
```

## Recorded results

The baseline is `2e04648`. Each packet count includes later retransmissions. Distinct counts compare complete AX.25 bytes with the FCS removed. Structured reports exclude unknown printable text and rejected payloads. GPS RMC/GGA fixes are included in structured reports.

| Track | Audio seconds | FCS-valid before → after | Distinct after | Structured before → after | GPS fixes | Dire Wolf packets | Matching occurrences |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1 · Off-air traffic | 1,549.32 | 960 → 1,003 | 835 | 282 → 823 | 109 | 1,003 | 991 |
| 2 · De-emphasized traffic | 1,549.92 | 611 → 966 | 809 | 193 → 790 | 99 | 983 | 962 |
| 3 · Repeated Mic-E | 307.32 | 100 → 100 | 1 | 0 → 100 | 0 | 100 | 100 |
| 4 · Mobile drive | 600.72 | 87 → 100 | 100 | 0 → 100 | 0 | 103 | 98 |
| 5 · Calibration tones | 69.01 | 0 → 0 | 0 | 0 → 0 | 0 | 0 | 0 |

One timed release run on an Apple M5 with Swift 6.4.2 processed all 195,662,080 audio samples in 37.53 seconds, about 109 times real time. Timing covered WAV reads, AX.25 decoding, APRS parsing and assertions using `CHROMASDR_TEST_FILTER='AX.25 WA8LMF'` on prepared files. It excluded fetching, audio conversion, compilation and the separate DTMF test.

The disc's `_READme.htm` describes Los Angeles 144.39 MHz discriminator audio with idle periods shortened and a separate mobile drive with multipath and fading. Track 2's filename and notes refer to the repeated signal, but the actual track shares **980** independently decoded packet occurrences with track 1. These tracks overlap and should be reported separately. Track 3 is one recorded Kenwood D700 transmission copied 100 times by the author. Track 5 is the KPC3+ calibration signal.

## Independent comparison

[Dire Wolf](https://github.com/wb2osz/direwolf) 1.8.1 served as an external check. For each converted WAV, copy the PCM bytes unchanged into a standard RIFF PCM header to remove Apple's extra `FLLR` chunk. Run `atest -h -F 0 track.wav` with bit correction disabled. Compare the hex rows of each decoded frame against ChromaSDR's `packet.frame.dropLast(2)`. Count each distinct byte string up to the lesser of its two occurrence counts. The two decoders can succeed on different packets. Track 1, for instance, contains 12 detections unique to each decoder despite equal totals. The reference decoder is unnecessary for the opt-in tests.

The packet parser distinguishes the command bit in the two endpoints from the repeated flag on digipeaters, following [AX.25 section 3.12](https://files.tapr.org/tech_docs/AX25/AX25.2.2.pdf#page=23). A single terminal CR or CRLF is common on this disc. The parser preserves the raw packet and all five binary Mic-E telemetry channels. It accepts [raw NMEA position reports](https://www.aprs.org/doc/APRS101.PDF#page=44) with an independent XOR checksum, valid [RMC](https://help.fieldsystems.trimble.com/r750/nmea0183-messages-rmc.htm) status or [GGA](https://help.fieldsystems.trimble.com/r750/nmea0183-messages-gga.htm) quality and bounded coordinates. Each traffic track contains 28 checksum-correct RMC sentences marked void, all rejected as fixes. The existing position model retains time to the second, course to the nearest degree and full fractional minutes in coordinates. RMC dates stay in the original packet. Tracker icons support GPSCnn, GPSEnn, common primary GPSxy codes and [legacy source SSIDs](https://www.aprs.org/doc/APRS101.PDF#page=103).

## DTMF calibration

A separate replay checks ten seconds at each track boundary with default DTMF settings. The recorded opening digits are 1, 2, 3, 4 and 5. The closing digits are 6, 7, silence after the last packet, 9 and 0. The notes list a final 8 on track 3, but a separate frequency check found no matching tone pair there or at the adjacent boundaries. A full pass across all five tracks also yielded exactly these nine digits, each about 100 ms. Requiring the two tones to explain at least half the input energy on acquisition suppressed a false 43 ms A in the spoken introduction to track 3. These are disc calibration cues. Off-air DTMF performance remains unmeasured.
