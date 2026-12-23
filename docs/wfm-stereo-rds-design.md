# WFM stereo and RDS

The native decoder recovers station identity, service name and RadioText from recorded broadcasts. In a [controlled mix](#weak-signal-recovery) at +16 dB it recovered 158 of 227 groups and the service name. The [local RTL-SDR recordings](#local-field-survey) alone yielded no complete groups.

## Signal path

1. Each WFM slice translates its station to DC. Above 240 kS/s the receiver filters the complex channel before measuring squelch power and applying the FM discriminator. The Hann-windowed low-pass has a 100 kHz cutoff and an 80–120 kHz transition on each side. The discriminator runs at the input rate up to 384 kS/s. At higher rates the filter also decimates to 384 kS/s. A three-tap correction compensates for the extra high-frequency attenuation of the phase difference after decimation.
2. The discriminator produces a real multiplex (MPX). `RDSTap` takes a separate copy **before** conversion to the 96 kS/s stereo path. This preserves the 57 kHz subcarrier. During a fade, the RDS branch gives less weight to phase differences between weak samples. The weight is `m / (m + 0.5 P)`, where `m` is the product of adjacent I/Q magnitudes and `P` is a 10 ms running estimate of channel power. Stereo, speaker audio and the Weak FM pilot meter use their own unmodified paths. Above 256 kS/s a CIC stage first reduces the tap rate. Bounded running sums in each stage preserve weak signals over long sessions with a constant tuning offset. The tap mixes 57 kHz to complex DC and resamples to 4,750 samples/s.
3. The stereo branch low-pass filters the MPX at 45 kHz when resampling to 96 kS/s. `WFMStereoDecoder` locks to the 19 kHz pilot, recovers L−R at 38 kHz and blends it with L+R. Each component gets DC blocking and 75 µs de-emphasis. The decoder emits interleaved stereo at 48 kHz and falls back to dual mono when pilot lock drops. The renderer, WAV recorder and playback resampler count frames per channel.
4. Each receiver publishes the selected slice’s stereo status and RDS value snapshot. Retuning, a rate or mode change, a sample gap, squelch closure and explicit reset clear the decoder history. The app clears the displayed station when the selected slice changes or a receiver retune takes effect, even on a paused stream. Each snapshot carries the tuning revision from demodulation so a delayed update cannot restore the old station after a quick tune away and back. Switching between live VFOs preserves each slice’s own decoder history.

Real 57 kHz reception needs enough MPX bandwidth. The 96 kS/s synthetic alias fixture checks continuity through the legacy low-rate path. Use the 192 kS/s and higher tests for unaliased RDS.

## Weak FM

Select **WFM**, tune to the center of the broadcast, and turn on **Weak FM** next to the mode picker. If the signal drops out, lower the squelch threshold. The setting affects WFM slices in this receiver and starts off. Switch it off for stereo, full treble and heavily modulated stations. Changing it resets WFM pilot and RDS acquisition.

The receiver narrows the complex channel to a 58 kHz cutoff on either side of the carrier before measuring squelch and detecting FM. The discriminator runs at up to 240 kS/s. A 10 ms running estimate of power and its variance identifies large envelope fluctuations. In those conditions it gives less weight to phase differences from low-amplitude sample pairs, reducing impulsive noise. The RDS tap still sees the multiplex, though the narrower RF filter can impair the 57 kHz subcarrier. The audio path bypasses the stereo decoder, low-pass filters at 5 kHz, applies DC blocking and 75 µs de-emphasis, and emits identical channels at 48 kHz.

### Noise reduction for narrow FM audio

With **Weak FM** selected, enable **Processing → Audio Processing → Noise reduction**. The [I/Q player](recordings-browser.md#compare-weak-fm-audio) offers the same default filter. Live reception lets you vary the reduction limit, minimum noise power and adaptation time. The defaults are 12 dB, −70 dBFS and 0.5 s.

The 5 kHz low-pass filter leaves very little energy in most of the 48 kHz audio spectrum. Measuring the lower quartile across all FFT bins therefore underestimated the remaining noise. Weak FM now measures the lower quartile of positive frequencies through 4 kHz. Each channel uses an overlapping 512-sample transform. Smoothing over about 30 ms and neighboring bins helps distinguish sustained harmonics from momentary peaks. Attenuation is more uniform for flat noise. Strong harmonics receive less attenuation.

The discriminator also estimates variations in the RF envelope. The mono resampler processes the depth estimate alongside the audio so both remain aligned across arbitrary buffer boundaries. The filter eases off for a steady carrier. Standard noise reduction adds 512 samples of delay at 48 kHz. It affects demodulated sound, including receiver audio recordings and UDP. I/Q recordings and the RDS multiplex tap precede this filter.

See [the 107.5 MHz comparison](validation.md#weak-fm-noise-reduction) for field results and controlled tests with a reference recording.

### Music

Enable **Weak FM** and **Noise reduction**, then select **Music**. Keep the same listening level when comparing passages. Start with 12 dB and reduce it if the attacks sound soft. The mode stays mono with the same 5 kHz audio limit. For a strong station, disable Weak FM for full bandwidth and stereo.

1. The demodulator estimates a stationary center line over 50 ms. If the remaining samples show coherent modulation and the envelope varies, it subtracts a weighted fraction of that line. A two-stage complex filter follows the estimated phase rotation during fades. Its bandwidth scales with sample rate. Stable envelopes need little correction. RDS keeps its independent multiplex path.
2. The spectral filter analyzes 2,048 samples every 512 samples at 48 kHz. It estimates background power after accounting for 75 µs FM de-emphasis. It smooths evidence for sustained notes over time and neighboring frequencies. A rise in upper-band energy opens the filter quickly for percussion.
3. Music adds 42.7 ms of delay in place of the standard filter’s 10.7 ms. Stable, clean test carriers retain their audio after aligning for this delay. Deep fades can still obscure a note or a voice.

See [listening and reference tests](validation.md#music-at-1075-mhz) for recordings and measured tradeoffs.

### Reading the 19 kHz peak

Weak FM measures the multiplex at the actual discriminator rate before the mono low-pass filter. A 19 kHz mixer and triangular averaging produce roughly 1,000 complex samples per second. Every two seconds the meter compares the strongest 0.5 Hz bin within 5 Hz of the nominal pilot with mean bin power 10–30 Hz away on both sides. A Hann window suppresses leakage. Both powers have a floor equivalent to a 0.04% modulation tone. A stream interruption or squelch closure restarts the measurement. Below 140 kS/s, the input cannot cover the full channel transition and the reading is unavailable.

Noise alone produces a positive peak because the meter picks the strongest of 21 bins. In 512 two-second windows of deterministic white noise at 240 kS/s, the median was 5.1 dB and the maximum was 10.8 dB. A high reading can come from a pilot or from interference. The value measures spectral contrast only and never sets stereo lock or confirms a station.

### Controlled reception tests

The [20 s Cambridge and local RTL-SDR mixture](#2026-12-18--weak-signal-follow-up) provides a known programme under progressively stronger interference. For each input, the test compared the mono average of the two output channels with ordinary WFM on the clean recording. Both were filtered to 200–4,000 Hz. After discarding 0.2 s at each end, the test aligned the signals by correlation and fitted the reference gain. The scores below are the ratio of fitted programme power to residual power in dB. This measures recovered content independently of volume and treble removal.

| Cambridge / local I/Q power | WFM | Weak FM | Change |
| ---: | ---: | ---: | ---: |
| −8 dB | −15.51 | −13.78 | +1.73 |
| −5 dB | −10.88 | −7.56 | +3.31 |
| −2 dB | −5.69 | −1.00 | +4.69 |
| +1 dB | 1.54 | 6.00 | +4.45 |
| +4 dB | 12.85 | 16.61 | +3.76 |
| +7 dB | 33.16 | 22.39 | −10.77 |
| +10 dB | 36.61 | 23.63 | −12.98 |

In a separate check, the first 4 s of the Cambridge recording were resampled to 2.048 MS/s and mixed with white Gaussian noise at −2 dB signal to noise in a 240 kHz reference band. The same score improved from −4.97 to +4.37 dB. These controls show why the mode is optional. When noise dominates, the residual can still exceed the recovered programme. On a strong signal the narrower filter can distort wide deviations.

With Weak FM enabled, the 20 s Cambridge recording yielded PI `C41A` and 202 complete RDS groups, including seven repaired groups. The normal path recovered 227 without repairs. Run `CHROMASDR_TEST_FILTER='Weak FM' swift run -c release ChromaSDRTests` for offline tests of noisy tone recovery at both sample rates, 19 kHz contrast, continuity across chunks, stereo restoration and isolation of non-WFM audio filters.

### Local check at 97.4 MHz

On 2026-12-18 a direct RTL-SDR probe compared 24 combinations of 1.024 and 2.048 MS/s, receiver centers of 97.15 and 97.65 MHz, automatic gain or 32.8 and 49.6 dB, and the default IF control or `ifm=10010`. Every run reported a tuner bandwidth warning. Only the digital filter widths were verified. Two further 4 s sweeps found a line at 19,000 Hz on 97.4 MHz, 11.4 and 14.0 dB above the mean bin power from 18.0 to 18.8 kHz with a 58 kHz channel half-width. The equivalent 107.5 MHz comparison reached 19.2 dB at 18,999.25 Hz. These narrow spectral peaks alone cannot establish stereo lock.

A 6 s check at 1.024 MS/s, 97.15 MHz center and 49.6 dB gain swept the VFO ±40 kHz in 5 kHz steps. The strongest 19 kHz peak was at 97.400 MHz with an experimental 28 kHz half-width, 18.8 dB over the same local spectral mean. Live audio through the native demodulator still contained heavy static at 97.4 MHz. Neither additional 28 and 18 kHz digital prefilters nor stronger experimental spectral subtraction yielded intelligible speech in those intervals. The probe processed the radio stream in memory.

## RDS decoding

Select **WFM** and expand **Settings → WFM · Stereo / RDS** in the receiver pane. **Valid** includes repaired groups. **Repaired** appears after the first successful correction and shows the groups and blocks recovered. Check **Update age** to see how recently the receiver decoded the station name or text.

The decoder matches opposite-polarity half symbols at 1,187.5 bits/s. For WFM, the filter gives the two outer samples of each four-sample symbol half the weight of the inner pair. The clock estimate averages matched energy over about 170 symbols. Squaring the complex symbols removes their polarity, so a running average can track the carrier axis independently of the stereo pilot. A sign change between successive projections onto this axis represents a one.

Four consecutive 26-bit blocks must pass the CRC and offset sequence A, B, C or C′, D. In version B, C′ repeats the programme identification (PI). A rejected candidate advances the search by one bit. Isolated A syndromes can increment the candidate block count in noise. Only a complete group establishes synchronization.

### Repairing a weak symbol

One inverted symbol changes two adjacent differential bits. Each of the 25 adjacent pairs within a block has a distinct CRC syndrome. When a block fails CRC, WFM tries the indicated pair only if the symbol’s projected power fell below 16% of its running mean. The repaired block must pass CRC at the expected offset. A group can contain at most two repaired blocks. A pair spanning two blocks is ineligible.

Acquisition requires an intact A block. Once synchronized, the decoder can repair A only at the expected 104-bit boundary and only if the result repeats the current PI. An intact A can still identify a new station. The public `RDSDecoder()` initializer accepts arbitrary real or complex baseband at 4,750 samples/s or higher and keeps strict CRC checking without repair.

`RDSState.validGroups` includes repaired groups. `correctedGroups` counts that subset and `correctedBlocks` counts the repaired blocks in those groups. Failed candidates contribute to neither repair count. The audio probe reports each nonzero count under `rdsFinal`.

### Lock and metadata

After four group periods without a complete group (about 350 ms), the decoder releases lock and discards partial PS and RadioText messages. It keeps any group currently under CRC validation so a timeout between bits 103 and 104 can still be followed by immediate reacquisition. The last published values remain available with ages measured on the sample clock. Ending the stream also discards unvalidated bits and resets symbol timing.

- A PI change clears the previous station’s metadata. The decoder reads traffic programme (TP) and programme type (PTY) from block B in each group.
- Groups 0A and 0B carry two programme service (PS) characters in D. The two low address bits select one of four pairs. The next bit carries decoder identification. A complete set refreshes PS. The decoder also reads traffic announcement (TA) and music/speech (M/S).
- Groups 2A and 2B use sixteen RadioText addresses. Each carries four characters from C and D in 2A, or two from D in 2B. A change in version or text A/B flag clears the message. Publication requires every character through the carriage return or the full 64 or 32 characters. Text uses the default G0 character set. Trailing padding spaces are removed.

The on-air formats follow [EN 50067, sections 1.6 and 3.1.5](https://poli.cs.vsb.cz/edu/apps/lab/EN50067.pdf) and the [IEC 62106-4 character table](https://standards.theiteh.com/catalog/standards/iec/a9170081-7d7e-4d69-b316-231429d024c0/iec-62106-4-2018).

## Reproduce the broadcast checks

From the repository root, run `CHROMASDR_TEST_FILTER='RDS broadcast' swift run ChromaSDRTests` for offline checks of repair limits, changing IDs, noise and the expected group boundary. The commands below replay the 20 s recording, both recordings, or both plus an accelerated two-hour RDS check.

```sh
scripts/rds-broadcast.sh
scripts/rds-broadcast.sh --wideband
CHROMASDR_RDS_SUSTAINED=1 scripts/rds-broadcast.sh --wideband
```

The script downloads the [96 MHz recording](https://www.cl.cam.ac.uk/teaching/1213/DSP/iq-fm-96M-240k.dat) and optionally the [97 MHz wideband recording](https://www.cl.cam.ac.uk/teaching/1213/DSP/iq-fm-97M-3.6M.dat) from the University of Cambridge [DSP exercises 13 and 14](https://www.cl.cam.ac.uk/teaching/1213/DSP/slides-4up.pdf#page=18). The files contain little-endian interleaved Float32 I/Q. The tests check the byte count and pinned SHA-256 in `RDSTapTests.swift` before decoding. The script removes its temporary downloads on exit. Ordinary package tests run offline without these files.

To reuse local copies, set one or both path variables. A missing file, partial download or changed digest fails the selected test.

```sh
CHROMASDR_RDS_CAMBRIDGE_IQ=/path/to/iq-fm-96M-240k.dat \
CHROMASDR_RDS_CAMBRIDGE_WIDEBAND_IQ=/path/to/iq-fm-97M-3.6M.dat \
CHROMASDR_TEST_FILTER='RDS Cambridge' swift run -c release ChromaSDRTests
```

## Recorded broadcast results

| Input | Tuned MHz | PI | PS | Complete groups | Of which repaired |
| --- | ---: | --- | --- | ---: | ---: |
| 240 kS/s, 20 s | 96.0 | C41A | `BBC Camb` | 227 | 0 |
| 3.6 MS/s, 3.559 s | 96.0 | C41A | `BBC Camb` | 39 | 0 |
| 3.6 MS/s, 3.559 s | 97.2 | CE83 | ` Cam FM` | 38 | 1 |
| 3.6 MS/s, 3.559 s | 98.5 | C201 | `Radio 1` | 39 | 0 |

The 20 s recording yielded identical state for fixed 16,384-sample chunks and uneven 1,003 / 7,777 / 20,001 / 123,219-sample chunks. All 227 groups passed with zero block errors. PTY was 9, TP and M/S were set, and TA changed from clear to set. The full RadioText was `BBC Radio Cambridgeshire        ...the sound of the county`. The short wideband recording contains only part of the RadioText cycle.

An additional replay retuned a single demodulator through all three stations with continuous sample indices and uneven buffers. At 96.7, 97.0 and 96.4 MHz the same recording yielded candidate blocks but no synchronization, PI or PS. Returning to 96.0 MHz recovered all 39 groups again.

### Accelerated replay with a tuning offset

The sustained check demodulates the 20 s recording once, interpolates the MPX from 240 to 384 kS/s and adds a DC term equivalent to a +1 kHz tuning offset at 75 kHz deviation. It feeds the same MPX through one `RDSTap` 360 times in 16,384-sample chunks. This covers two hours of signal time in an accelerated replay. The separate hardware tests measure wall-clock reception.

All 360 checkpoints passed. Each pass added 227 groups, yielding **81,720 accepted groups**, 359 repaired blocks and zero block errors. Lock, PI C41A, PS `BBC Camb` and the full RadioText were present at every checkpoint. The maximum age of the most recent group was 81.26 ms against a 100 ms limit.

The recording ends inside block D’s checkword. A separate trace showed how the artificial joins affect this count. The first pass recovered all 227 complete groups. On each repeat the decoder repaired one group spanning the join, missed the first complete group of the new pass and recovered the remaining 226. The repaired payload `C41A E521 4243 C202` matched the four information words independently read at the end of the file. In normal reception an indexed sample gap resets the decoder.

### VFO timing and independent checks

For a separate CPU timing check, the 3.559 s wideband recording was recentered at 96.6 MHz and resampled to 2.048 and 2.097152 MS/s. With 16,384- and 32,768-sample buffers, the optimized VFO bank processed the recording in 0.739–0.867 s for one slice and 1.473–1.549 s for two simultaneous slices. Every dual replay recovered 39 BBC Camb and 38 Cam FM groups. These timings include buffer copies and exclude device I/O and spectrum rendering. In the 2.048 MS/s dual replay one 16,384-sample buffer took 8.367 ms against an 8 ms arrival interval. The 99th percentile was 4.042 ms.

An independent offline check used a 9,500 samples/s complex baseband, phase recovery from the squared signal and a search across eight symbol phases for complete CRC-valid groups. Every information word in the 116 native wideband groups matched the independent results, including the repaired Cam FM group. Four 0A codeword sets from the 96 MHz recording are retained as a small deterministic regression. A separate 0.7 s, 192 kS/s [Finnish MPX recording](https://github.com/windytan/redsea/tree/master/test/resources) (`mpx-testfile-yksi.flac`) yielded seven groups, PI 6201 and PS `YLE YKSI` after conversion to Float32 MPX.

### Paced rtl_tcp replay

To check the running app, start the loopback server from the repository root.

```sh
uv run --python 3.12 scripts/rds-gui-replay.py
```

The script downloads the original 20 s Cambridge recording. To reuse a local copy, append its path. Both routes check the byte count and SHA-256 before conversion. Add `--port 0` if port 1234 is busy.

1. In **Connect Radio…**, select **rtl_tcp** and enter `127.0.0.1` and the printed port. Use 96 MHz, 2,048,000 samples/s, 0 ppm and automatic gain.
2. Click **Connect**. Once receiving, click **Done**, choose **WFM** and expand **Settings → WFM · Stereo / RDS**. Look for stereo lock, PI `C41A`, PS `BBC Camb` and the full RadioText above. The recording loops every 20 seconds. An interrupted group at a loop boundary can increment the error or repair count.
3. Tune the receiver center to 97.5 MHz for blank I/Q. The station details should clear. Return to 96 MHz to restart the recording, then disconnect and press **Ctrl-C** in the terminal.

#### Receiver snapshot checks

On 2026-12-18 a local test server replayed the 20 s Cambridge recording through `RTLTCPDevice`, the receiver processor and the app’s throttled `ReceiverSession` snapshots. The server used loopback only. This tests recorded I/Q through the app, separately from the physical radios and from network-distance testing.

The manual check used a temporary test server and a probe that sampled the active session every 8 ms. To repeat it, use an rtl_tcp fixture with the following settings.

1. Resample the 96 MHz recording from 240 kS/s to 2.048 MS/s with a polyphase ratio of 128/15. Scale both components by `116 / peak complex magnitude` using the original recording’s peak. Add 127.5, round and clamp to unsigned bytes, I before Q. The test produced 81,920,000 bytes without clipping.
2. Send a 12-byte `RTL0` header with big-endian tuner type 4 and gain count 22. Read the client’s five-byte commands. Use 96 MHz, automatic gain, WFM and −85 dBFS squelch with speaker and UDP audio off. Send 16,384 complex samples every 8 ms for 2,500 blocks.
3. Pause the server, retune the receiver to 97.5 MHz and check the selected station 600 ms after application. Send one second of constant I/Q pairs (127, 128), tune back to 96 MHz and replay the first three seconds. Repeat with a fixed receiver center and the selected VFO at 96.4 MHz during the pause. Send the original samples for the off-channel interval in that run.

Both initial 20 s runs published 227 groups with zero block errors, stereo lock, PI C41A, PS `BBC Camb`, the full RadioText above, PTY 9, TP and M/S set and TA changing from clear to set. The app reported no queue loss. Before the fix, both paused retunes still showed the old station at 600 ms. After the fix, both cleared at application, remained clear during the pause, reacquired the station on return and cleared on server EOF. A separate explicit disconnect cleared a live 227-group snapshot.

Three shorter checks used the first three seconds of the same recording.

- Changing gain to 12.5 dB preserved the station. A +25 ppm trim cleared it, with a 96,002,400 Hz readback at a 96 MHz dial. Replaying the samples recovered 33 groups with zero block errors.
- While paused, selecting the 96.1 MHz VFO and immediately returning to the 96 MHz VFO cleared the display. A single 8 ms block restored the 33 groups and stereo lock held by the continuously tuned 96 MHz slice. Retuning that slice to 96.4 MHz and back during another pause left zero groups and no pilot lock after one block. A fresh three-second replay recovered 33 groups.
- After a change from 2.048 to 1.024 MS/s, the processor received a block of 2,048 samples labeled with the previous rate. The app kept the RDS display clear. Sending every second I/Q pair from the recording at the new rate recovered 33 groups and stereo lock. Remote streams use the negotiated rate from readback because SpyServer can supply a higher rate than requested.

Run `CHROMASDR_TEST_FILTER='receiver hides stale' swift run -c release ChromaSDRTests` offline to exercise delayed snapshots, rate mismatches, VFO selection, rapid retuning and reacquisition.

## Testing for a repeated PI

The offline [weak-signal diagnostic](../scripts/rds-weak-pi.py) looks for a programme identifier (PI) that repeats across groups. Use continuous unsigned interleaved I/Q (`.cu8`), little-endian complex float32 I/Q (`.iq`) or a real float32 FM multiplex (`.f32`). The offset is the station frequency minus the recording center in Hz. For a multiplex, omit the offset.

```sh
uv run --python 3.12 scripts/rds-weak-pi.py --self-test
# 107.5 MHz station, 107.25 MHz center
uv run --python 3.12 scripts/rds-weak-pi.py capture.cu8 --rate 1024000 --offset 250000
```

The script uses 8–120 whole seconds and drops the final fraction. It fits the clock, symbol and group timing and PI on the first 60%, then tests that prediction on the remainder. The PI and frame position must both rank first. The score must also be at least six standard deviations above a reference built from 20,000 random shifts of four-group chunks, with an empirical tail fraction at most 0.0001.

Treat a candidate as a lead for an independent recording. Interference or repeated samples can invalidate the random-shift comparison, and the score has no adjustment for searching many settings. It cannot verify a complete group, PS or RadioText. The diagnostic always reports `metadata_verified: false` and leaves the app unchanged.

## Local field survey

### Weak-signal recovery

**Saved RTL-SDR signals.** The revised WFM decoder replayed four earlier recordings of 107.5 MHz at 1.024 MS/s (315.392 s total) and three of 97.4 MHz at 2.048 MS/s (4.8 s total). The 97.4 MHz station was 280 kHz below the receiver center, with automatic gain, 32.8 dB and 49.6 dB. All 10,156 buffers passed squelch. Neither frequency produced stereo lock, a complete group or a PI. These are repeat checks of the surveys below. Local RDS service remains unconfirmed.

**Controlled mix.** The test added the 20 s Cambridge recording to the same 20 s of local 107.5 MHz I/Q used in the [earlier comparison](#2026-12-18--weak-signal-follow-up). The local recording was centered 250 kHz below the station. After removing the mean, shifting the station to DC and resampling by 15/64 to 240 kS/s, the mixer scaled both recordings to unit RMS, set the relative power and normalized the combined peak to 0.95. Both native builds used ordinary WFM, 32,768-sample buffers, −120 dBFS squelch and no further DC removal. The ratios below compare two recordings, so they depend on this background and channel width.

| Cambridge / local I/Q power | Groups at `2189256` | Current groups | Of which repaired | Repaired blocks | Current metadata |
|---|---:|---:|---:|---:|---|
| Local alone or +10 dB | 0 | 0 | 0 | 0 | None |
| +13 dB | 0 | 11 | 9 | 14 | PI `C41A` |
| +16 dB | 3 | 158 | 83 | 105 | PI and PS `BBC Camb` |
| +19 dB | 101 | 217 | 27 | 28 | PI, PS and full RadioText |
| +22 dB | 214 | 227 | 4 | 4 | PI, PS and full RadioText |
| +25 or +28 dB | 227 | 227 | 0 | 0 | PI, PS and full RadioText |

Across the four mixes from +13 to +22 dB, **all 613 groups** matched the +28 dB reference and an independent CRC decode of the clean recording. The comparison paired groups by sample position and checked all four 16-bit information words, including the 123 groups with 151 repaired blocks. The maximum timing difference was one sample at 4,750 samples/s. The six lower mixes from −8 through +7 dB in 3 dB steps yielded zero groups. A separate 80 s synthetic noise test produced no PI. With a different valid PI in each of 64 successive groups, the decoder published no PS or RadioText.

For station metadata, leave **Weak FM** off when possible. Its narrower RF filter yielded 15 groups at +16 dB and 97 at +19 dB on these same inputs. The [audio comparison](#controlled-reception-tests) measures speech-band recovery separately.

**Processing time.** Seven paired runs alternated which optimized build ran first. Median elapsed times include file reads, SHA-256, I/Q conversion and WFM demodulation through audio frames. The test excludes radio I/O, rendering and speaker scheduling.

| Input | Signal time | `2189256` | Current | Current replay speed |
|---|---:|---:|---:|---:|
| Cambridge, 240 kS/s | 20 s | 0.726 s | 0.755 s | 26.5× |
| +16 dB mix, 240 kS/s | 20 s | 0.965 s | 0.959 s | 20.9× |
| 107.5 MHz, 1.024 MS/s | 92.16 s | 10.820 s | 7.033 s | 13.1× |

The local benchmark files under `dist/validation/multipane-4e0d794/rds/` include `perf.jsonl`, `after.jsonl`, `audit/result.log`, `audit/compare.log` and `sustain.log`. The baseline is also in `dist/validation/integration-2189256/rds/baseline.jsonl`. The [broadcast checks](#reproduce-the-broadcast-checks) use public recordings and synthetic controls. Repeating the exact mixes requires the saved local I/Q.

### 2026-12-18 · Weak-signal follow-up

**Local reception.** Native WFM recovered zero complete groups from 22 new RTL-SDR files totaling 548.7168 s. Fifteen short recordings (53.1008 s) varied gain and sample rate. Seven longer recordings (495.616 s) covered 107.5 MHz and alternate frequencies around 87.55, 88.85 and 89.9–90.1 MHz. All 27 capture hashes matched. The totals exclude four clipped gain trials and one rejected sample rate. Each file counts once regardless of replay settings.

Across 16 frequencies, 44 native replays without DC removal passed all 108,952 chunks through squelch and rejected 2,273 candidate blocks. Another 36 replays with DC removal passed 78,232 chunks. Neither set reached pilot or stereo lock. Two separate 92.16 s recordings at 107.5 MHz showed a stable 18,999.48 Hz pilot in offline analysis. The repeated PI search returned no candidate in 15 I/Q tests spanning the seven long recordings and the earlier app capture, two alternate multiplex tests or 42 pilot-aided tests. These tests reuse the same samples.

**Independent checks.** On a 65.536 s capture at 107.5 MHz, a limited cross-product discriminator raised the pilot peak from 41.2 to 45.1 dB above the 17–21 kHz median in the same 150 kHz channel. Across 155 replays of the seven long recordings, neither strict CRC checks nor [Redsea with error correction](https://github.com/windytan/redsea/tree/b16943e17f6b954c87a70a35307691fc1bf5b735) recovered a complete group. The comparison included amplitude weighting, two-sample phase differences and frequency tracking. Isolated partial blocks cannot identify a station. These observations leave the presence of a local RDS service unresolved.

**Offline control.** The 20 s Cambridge recording was added to 20 s of local 107.5 MHz I/Q resampled to 240 kS/s. The two independent decoders used a limited cross-product discriminator with a 95 kHz channel half-width. The results below apply to this mix only. Redsea counts include only rows with all four words present after error correction.

| Cambridge power relative to local I/Q | PI candidate | Native groups on Dec 18 | Strict CRC groups | Redsea complete rows |
|---|---|---:|---:|---:|
| Local I/Q alone | None | 0 | 0 | 0 |
| +4, +7 and +10 dB, each | `C41A` | 0 | 0 | 0 |
| +13 dB | `C41A` | 0 | 3 | 23 |
| +16 dB | `C41A` | 3 | 36 | 166 |
| +25 dB | `C41A` | 227 | 218 | 224 |

Mixes at −8, −5, −2 and +1 dB produced no PI candidate. Synthetic checks recovered both stable IDs, rejected all four controls (changing ID, noise, silence and periodic interference) and recovered `6201` in all 57 timing trials spanning −90 to +90 ppm.

Local evidence under `dist/validation/weak-rds-4bea05c/` includes `rf/accepted.sha256`, `rf/measurements.tsv`, `rf/phase.log`, `standard/metrics.txt`, `standard/mix/`, `front/README.md`, `front/summary.txt`, `front/mix_*.jsonl` and `soft/cli-*.jsonl`.

### 2026-12-18 · RTL-SDR and app

**No local PI, PS or RadioText was verified.** The RTL-SDR captured 47 files at 2.048 MS/s, totaling 156.784 s of distinct signal time. Both the native decoder and an independent CRC decoder found zero complete groups. No decoder thresholds changed.

| Acquisition | Coverage and result |
|---|---|
| 39 band captures, 62.4 s | At each of automatic gain, 32.8 dB and 49.6 dB, 13 receiver centers covered 87–108 MHz. Native WFM tested 421 frequencies spaced 50 kHz apart. Overlapping spans gave 1,392 runs and 139,200 unsquelched chunks with no stereo lock. |
| Seven targeted captures, 74 s | Rechecked 89.9–90.2, 96.9, 101.2, 101.4 and 107.5 MHz. Tests included 260–600 kHz tuning offsets, a 290 kHz hardware filter at 107.5 MHz and native DC removal both on and off. |
| App recording, 20.384 s | WFM at 107.5 MHz, receiver center 106.95 MHz, 49.6 dB gain, −85 dBFS squelch. All 41,746,432 I/Q pairs were recorded with zero indexed gaps or drops. Native replay passed all 1,274 chunks through squelch. All 16 candidate blocks failed to yield a group. |

The independent decoder checked 420 frequencies from 87.05–108 MHz at 70, 90 and 105 kHz channel half-widths. It also tried pilot-aided recovery on the app recording. A line near 19,000.2 Hz was visible, but at 90 kHz half-width the mean power in 55–59 kHz was just 0.074 dB above 60–64 kHz. The Cambridge control at the same rate and +550 kHz offset measured +15.33 dB and yielded 45 groups in 4 s. Both decoders recovered 227 groups from the original 20 s control.

Local logs, SHA-256 manifests and replay helpers are in `dist/validation/local-rds-af3cb0c/`. To distinguish weak reception from an absent RDS service, compare the same station with a known working RDS receiver and an FM-band antenna at the test location.

### 2026-12-17 · Earlier survey

On 2026-12-17 the RTL-SDR captured unsigned 8-bit I/Q at 2.048 MS/s across 87.5–108 MHz. The survey used 1.8 s per tune, twelve centers at 32.8 dB gain and fourteen centers each at automatic gain and 49.6 dB. A 50 kHz frequency grid and multiple extraction widths placed the strongest 19 kHz pilot candidates at 107.5 and 90.1 MHz, respectively 28.6 and 26.1 dB above their local spectral medians. The narrow line near 18,999.4 Hz on 107.5 MHz contributed only 1.5–2.2% of power in the 17–21 kHz band. The stereo lock test requires a coherent tone accounting for at least half of tracked pilot-band power in addition to its level and dwell checks.

Four longer captures covered 107.5 MHz for 20 s at 32.8 dB and 10 s at automatic gain, 90.1 MHz for 12 s at automatic gain, and 107.5 MHz for 12 s with the station 550 kHz above the receiver center at 32.8 dB. Native WFM replay produced zero complete groups and no stereo lock across 6,754 unsquelched chunks over all 54 s. Independent channel extraction and CRC checks also found zero. Power in 55–59 kHz exceeded that in 60–64 kHz by only 0.08–0.16 dB, compared with 16.08 dB for the Cambridge recording. These captures establish the absence of spurious metadata on the tested signals. The local observations do not establish whether the stations broadcast RDS under better reception conditions.

See [hardware validation](validation.md) for the separate simultaneous RTL-SDR and Pluto tests.
