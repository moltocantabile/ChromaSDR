# Motion clip validation

On 2026-12-18 the native spectrum analyzer and motion recorder produced 16 clips from three recorded radar scenes. Optical measurements confirmed movement around all 16 trigger times. Four separate one-second intervals with little body movement stayed idle. This checks the recording path under measured changes in reflected RF power. It does not measure motion tracking accuracy or the fraction of all movements detected.

## Reproduce the radar replay

Run from the repository root with an internet connection.

```bash
scripts/motion-replay.sh
```

The script downloads about 2.1 MB into a temporary directory and runs three optimized tests. Each test checks the original file length and SHA-256 before parsing. The default suite needs no download. To reuse copies of the three CSVs, put them in a single directory and set `CHROMASDR_MOTION_RADAR_DIR` to its path with `CHROMASDR_TEST_FILTER='motion radar replay' swift run -c release ChromaSDRTests`.

The recordings come from Kevin Chen, Kenneth W. Parker and Anish Arora’s [MoCap2Radar v3](https://huggingface.co/datasets/ACICULA/mocap2radar), licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The [pinned revision](https://huggingface.co/datasets/ACICULA/mocap2radar/tree/9ff81180fab91238a0125d6e0befe749b52337a1) includes the original radar and motion-capture CSVs, `config.yaml` and `SHA256SUMS`. The experiment used recorded 5.8 GHz complex returns and the corresponding optical tracks. Neither physical radio in this workspace captured the radar returns.

## Measurement

The replay skips the beacon column and the first 13 radar samples for the v3 50 ms startup delay. It converts the ADC values with `(value - 2048) / 2048` and uses complete 250 ms frames within the optical coverage. Each 64-sample I/Q block at 256 samples/s feeds a 64-point Hann FFT with the standard eight-frame power average. The recorder uses its default 6 dB threshold, 100 ms pre-roll, 500 ms post-roll and 5 s duration limit. Only the lifetime clip budget increases so the entire take can run.

| Take | Analyzed duration | Trigger times in seconds | Optical displacement |
|---|---:|---|---:|
| DiagonalLong4 | 119.75 s | 8.25, 14.50, 33.25, 57.00 | 0.95–1.18 m |
| DiagonalLong4Fast | 81.00 s | 12.25, 15.50, 23.00, 49.25, 61.75, 68.00, 75.00 | 2.13–2.37 m |
| RandomWalk2 | 301.25 s | 35.00, 90.00, 162.75, 220.75, 269.75 | 0.61–1.39 m |

For an independent check, the original optical files under `raw/v3/mocap` were verified against the same manifest. At each 240 Hz Vicon frame take the coordinate-wise median of the 53 body markers in millimeters, ignoring missing coordinates. Use only the subject rows before `Radar9_20`. For a trigger at block start time `t`, the table gives the range of Euclidean displacements between positions at `t − 0.25` and `t + 0.75` seconds. The versioned configuration specifies 240 Hz for v3 and 250 Hz for v2. The replay checks recorded trigger times against these observations without downloading the larger optical files.

The one-second near-rest controls begin at 0 and 118.75 s in DiagonalLong4 and at 0 and 80 s in DiagonalLong4Fast. Over each control the diagonal of the bounding box of median positions measured 40–63 mm. Each control starts with a fresh FFT and recorder. No frame entered attack, active or hang.

All 16 clips ended after post-roll. The first index preceded the trigger by 26 samples, rounded up from 100 ms. The tests check clip bounds, write each buffer through `IQRecorder`, then read from zero through EOF using `IQPlaybackSource` in 43-sample chunks. They verify uninterrupted indices, the native file checksum and exact equality with the original normalized I/Q slice.

The same inputs also passed through an armed `ReceiverProcessor` with a 32,768-point display FFT. Its snapshots contained identical buffers for the first four clips in each take, then stopped emitting clips at the standard limit (12 clips total).

## Full-block analysis

The receiver runs a separate motion analyzer while armed and within the clip budget. Its FFT uses the smaller of the display size and 2,048 points. For low-rate replay, it halves the size until the window fits the 100 ms pre-roll or reaches the 64-point minimum. The analyzer uses corrected I/Q, the chosen window and power averaging, independently of display peak or minimum hold. The saved samples come from the original input.

The analyzer takes the strongest power per bin across half-overlapping FFTs and aligns the final window to the end of each block. It carries half a window into the next block, including when each input is exactly one FFT long. Short chunks accumulate until there is a complete window.

The cross-boundary FFT can catch a burst near a tapered edge. Its peaks can also hide changes within the current block. The detector therefore keeps separate averages and noise estimates for the peaks with and without that FFT. The stronger score drives one shared attack, hang, cooldown and recording decision per measured block. Every input contributes raw samples to the recorder. A gap or change in tuning, rate, FFT size, window, averaging or I/Q correction clears the pending samples and both histories.

The first complete measurement sets the baseline. Trigger times refer to the start of an input block. A partial final window can remain unmeasured when a short stream ends, and brief or weak bursts can fall below threshold. The earlier version skipped the boundary FFT on exact-sized inputs. The revised detector kept its 15 trigger times and added one at 220.75 s in RandomWalk2, with 0.883 m of measured displacement.

## Boundary and noise checks

At 2.048 MS/s, a 256-sample complex tone at +256 kHz and amplitude 0.25 straddled the boundary after eight 2,048-sample blocks. Each component also carried seeded uniform noise within ±0.01. With a 2,048-point Hann FFT and eight-frame averaging, the earlier detector peaked at 1.34 dB. The new trigger score was 20.28 dB, above the unchanged 6 dB threshold. The receiver test repeats this with 1,024, 2,047, 2,048, 2,049 and 4,096 samples per block. All five detected the burst and stayed idle on the corresponding noise alone.

A separate sweep tested bursts of 128, 256 and 512 samples at both the boundary and the middle of a window across the same five chunk sizes. All 30 triggered. Nine stationary controls combined FFT sizes of 64, 512 and 2,048 with carrier amplitudes of 0, 0.1 and 0.5 in noise within ±0.1. Each control used 2,100 continuous blocks of varying lengths from 1 to 65,535 samples. None triggered or reset.

## Local RTL-SDR comparison

The [broadcast survey](wfm-stereo-rds-design.md#local-field-survey) provided four additional 2.048 MS/s captures totaling 54 s, centered at 90.1, 106.95 and 107.5 MHz. Replay used 3,375 consecutive 32,768-sample blocks with the default 2,048-point FFT, eight-frame averaging and 6 dB trigger threshold. The original per-bin comparison triggered at 16 ms on every recording and produced 28 clips with the lifetime limit raised. The revised detector produced zero. These captures lack a physical movement reference.

For a separate sensitivity check, each recording received a synthetic complex tone at +256 kHz and amplitude 0.25. Separate runs placed a 512-sample or 2,048-sample burst at the start, middle or end of the block beginning at 2 s. These durations correspond to 0.25 and 1 ms. A seventh run used a 160 ms tone. All 28 runs triggered on the first block containing the tone and saved a single clip with 100 ms of pre-roll before that block. Each clip began at sample 3,891,200. The harness checked every sample against the original input including the injection.

The harness then used the same RTL bytes as a workload with Pluto's 16,384-sample blocks, a nominal 2,097,152 samples/s, and a 32,768-point display FFT. The sample data was unchanged and the timescale was adjusted. The unmodified workload stayed idle. Repeating the seven injection patterns per recording, with frequency set to one eighth of the nominal sample rate and the long tone spanning ten blocks, yielded another 28 exact clips. This checks the receiver at Pluto's block cadence without a live Pluto session.

An optimized harness timed each call to the armed `ReceiverProcessor.process` in raw mode with a monotonic clock on the unmodified inputs. These timings include the display spectrum calculation and motion recorder. They exclude file reads, sample conversion, UI rendering and disk writes.

| Replay | Blocks | Block interval | Median | 99th percentile | Maximum |
|---|---:|---:|---:|---:|---:|
| RTL-SDR | 3,375 | 16 ms | 0.443 ms | 0.803 ms | 55.924 ms |
| Pluto cadence | 6,750 | 7.8125 ms | 0.272 ms | 0.368 ms | 0.836 ms |

These elapsed times include actor scheduling while other builds were running. The longest RTL-SDR call exceeded three block intervals. This unpaced file replay checks processing cost. Live queue delivery under load requires separate measurement.

A separate synchronous pass timed just the motion analyzer and recorder on the same blocks. Median, 99th percentile and maximum were 0.404, 0.619 and 0.980 ms for RTL-SDR, and 0.301, 0.459 and 1.156 ms at Pluto cadence.

The detector compares the strongest bin in sliding windows up to eight bins wide, capped at one sixteenth of the spectrum with a minimum of one bin. A carrier shift can change an overlapping window even when its amplitude stays constant. The detector removes the common offset, estimates background change from the remaining absolute differences and increases the noise allowance logarithmically with the number of frequency regions. Each window also retains a temporal estimate. A strong neighboring carrier can mask a weaker signal. Lower averaging or a lower threshold can increase incidental triggers.
