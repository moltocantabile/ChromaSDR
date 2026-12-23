# Decoder Registry and Motion Clips

## AX.25/APRS decoder

ChromaSDR decodes 1,200 baud AX.25 from 48 kHz mono audio. Two parallel AFSK detectors handle flat discriminator audio and de-emphasized speaker audio. Each recovers the clock and decodes 1,200/2,200 Hz tones, NRZI and HDLC. The decoder checks bit stuffing, CRC-16/X.25 and addresses before reporting a packet. It merges simultaneous copies from the two detectors and retains later repeats.

APRS reports include uncompressed and compressed coordinates, checksum-verified GPS RMC/GGA fixes, symbols, timestamps, course and speed, altitude, messages and acknowledgments, status, objects, items, weather, standalone T# telemetry and Mic-E. Mic-E fields cover message codes, ambiguity, GPS freshness, legacy and T# telemetry and base-91 altitude. One terminal CR or CRLF is accepted while the original AX.25 bytes and binary telemetry channels are preserved. The packet pane displays structured reports and retains unknown printable payloads. Live and recording views escape control characters in the displayed text.

The receiver pane exposes an **AX.25 / APRS** disclosure. Decoding is off by default. When enabled, only the selected slice's audio is submitted to a bounded serial `DecoderRegistry`; newer input supersedes older pending work. The pane shows job state, progress, errors, and up to 64 recent packets.

The registry is decoder-agnostic. A new decoder conforms to `DecoderTask`, registers a stable ID, declares an input byte limit, and returns a `Sendable` output. Cancellation invalidates stale results but cannot preempt a synchronous decode already running.

Independent synthetic fixtures exercise clock drift, tone offset, shared flags, bit stuffing, CRC failures, noise, abort recovery, chunk boundaries and adjacent VFO slices. The [NO-84 and WA8LMF replays](ax25-validation.md) add satellite I/Q, off-air discriminator audio, de-emphasized traffic, a mobile drive test and positive and negative controls. In I/Q Playback select **AX.25**, then **Play** to decode FM at the center of the recording.

## POCSAG pager decoder

The same registry hosts the POCSAG decoder for 512, 1200 and 2400 baud. Select **FM** for direct binary FSK. The decoder detects either polarity from the 48 kHz mono discriminator signal, checks BCH(31,21) and parity, and recovers messages across 16-codeword batches. A separate delay-product detector still accepts the legacy audio FSK tone pair.

POCSAG is off by default. The receiver pane provides baud selection, status/errors, and a bounded message list. Audio-gap and superseded-input resets are decoder-specific, so AX.25 and POCSAG cannot reset each other. [POCSAG validation](pocsag-validation.md) uses synthetic I/Q at all three rates and an independent decoder comparison. Off-air paging remains unverified.

## Morse/CW text decoder

The registry also hosts a streaming Morse decoder for selected-slice 48 kHz mono/stereo audio. It uses quadrature tone detection with DC rejection, hysteresis, adaptive dot/dash timing, standard and Farnsworth gap classification, whole-burst text buffering, and bounded output. Ambiguous isolated marks are suppressed rather than guessed when no timing evidence exists.

Morse is off by default. The receiver pane provides tone frequency, threshold, minimum/maximum WPM, Farnsworth WPM, status/errors, and a bounded text list with estimated WPM and sample range. Validation covers common characters/punctuation, 5–40 WPM, 600/720/800 Hz tones, clock drift, noise/wrong tones/DC, one-sample chunks, stereo, reset, invalid configuration, selected AM/VFO audio, squelch gaps, and AX.25/POCSAG coexistence. No on-air Morse capture was validated.

## DTMF signaling decoder

The registry also hosts a streaming DTMF decoder for selected-slice 48 kHz mono/stereo audio. It uses a quadrature correlator bank over the eight standard row/column frequencies plus guard probes, with normalized coherent power, twist/dominance/energy validation, hysteresis, minimum tone/gap timing, repeat handling, and bounded sequence output with per-digit timing.

DTMF is off by default. The receiver pane provides enable, minimum-power/twist/tone/gap controls, status/errors, and a bounded sequence list with digits, sample range, and digit timings. Validation covers all sixteen symbols including A–D, rejection of noise, single tones and off-frequency pairs, clipping, twist, timing drift, chunk boundaries, stereo, reset, invalid configuration, bounds, repeats and coexistence with AX.25/POCSAG/Morse. The [WA8LMF replay](ax25-validation.md) checks nine recorded DTMF calibration cues and guards against false detections in the spoken introductions. These cues were added during disc production.

## Motion-triggered RF clips

The **Motion Clip** controls follow frame-to-frame changes in overlapping local spectral peaks. The detector subtracts common gain changes and compares the remaining variation with both the current spectrum and a running noise estimate. A deep fade in a single noise bin no longer starts a clip. A sample gap or a change to tuning, rate, FFT size, window, averaging or I/Q correction clears the detection history and any unfinished clip.

While armed, a separate analyzer examines the full corrected I/Q block, including any odd tail. A half-overlapping FFT catches bursts across block boundaries. The detector compares spectral peaks with and without that extra window to their own histories, then applies the stronger score once per block. Short chunks accumulate until a complete FFT is available. The analyzer uses the selected window and averaging count, ignores display holds and caps the motion FFT at 2,048 points. The display keeps its original FFT size and history.

When armed, the recorder retains raw full-span I/Q across a bounded pre-roll and post-roll. A new trigger during post-roll keeps the same clip open through the next release. Completed clips use the existing clip-save path. Maximum duration, clip count, bytes and buffer count are bounded. Motion detection and recording are off by default.

The [physical motion replay](motion-validation.md) recovered 16 clips across three radar recordings with optical position references. Each clip survived a native file round-trip with identical I/Q. Four near-rest windows stayed idle. A spectrum change can also come from a transmitter or interference, so a trigger alone cannot establish physical movement.
