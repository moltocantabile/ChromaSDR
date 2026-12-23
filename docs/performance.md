# Receiver processing and audio latency

## Two simultaneous slices

On 2026-12-18, an Apple M5 on macOS 27.2 with Swift 6.4.2 ran release builds of `4b88f1c` and the vectorized resampler. Four trials per build and rate alternated the order of the two binaries. Each row shows medians of the four per-run results. CPU time includes simulator generation, FFT, both slices, and harness overhead. Per-sample CPU divides combined user and system time by the actual complex sample count.

| Requested rate | Build | Bank p50 | Bank p95 | Process CPU per sample | Delivered rate |
|---|---|---:|---:|---:|---:|
| 3.2 MS/s | Baseline | 3.387 ms | 4.388 ms | 292 ns | 2.221 MS/s |
| 3.2 MS/s | Vectorized | 0.994 ms | 1.343 ms | 151 ns | 2.205 MS/s |
| 2.048 MS/s | Baseline | 2.292 ms | 2.821 ms | 188 ns | 1.630 MS/s |
| 2.048 MS/s | Vectorized | 0.883 ms | 1.177 ms | 116 ns | 1.606 MS/s |

All 16 runs finished with zero dropped samples and discontinuities. The simulator paces its own generation and delivered fewer samples than the requested rate. These measurements quantify processing cost. Use the hardware soak tests for device throughput.

```sh
swift build -c release --product ChromaSDRStress
for rate in 3200000 2048000
do
    /usr/bin/time -lp .build/release/ChromaSDRStress --device simulator \
        --slices 2 --seconds 5 --rate "$rate" --fft-size 16384
done
```

The original profile spent the most CPU samples in the scalar complex FIR. The new path splits I/Q into contiguous blocks of at most 32,768 samples. Each filter keeps its last tap span across calls and evaluates both channels with Accelerate's `vDSP_dotpr2`. Centered filters omit the imaginary coefficients. Offset filters use a second pair of dot products. Strided interleaved dot products were slower in several cases and were discarded.

## Accuracy and replay

- A release comparison of ten input and output rate combinations used uneven blocks of 1 through 65,537 complex samples. Output counts matched the original FIR and the largest component difference was 2.98 × 10⁻⁶ full scale. Reduction order changes floating-point rounding.
- The DSB impulse tests check the 48 kHz output delay at 96 kS/s, 192 kS/s and 3.2 MS/s. Peaks follow the impulse by 48, 40 and 36 output frames respectively. Other tests compare whole and split USB, LSB, CW and FM audio.
- Two separate single-slice banks replayed the Cambridge 3.6 MS/s recording in series. Each delivered 170,831 stereo frames. BBC Camb and Cam FM retained 39 and 38 valid RDS groups. The respective audio signal-to-difference ratios were 119.5 and 120.4 dB against the original implementation. The two-slice live limit remains 3.2 MS/s.
- During prolonged discriminator DC, roundoff alone could produce spurious RDS block candidates. The RDS tap keeps the sample clock and zeros residuals below one full-scale Float ULP. A regression checks no false blocks, then all 13 fixture groups, after both positive and negative offsets.

Run `scripts/rds-broadcast.sh --wideband` for the recorded station checks. The default package suite also exercises the impulse, split-buffer and sustained-DC cases.

## Bounded speaker queue

At 225,001 S/s, one 32,768-sample RTL read produces about 146 ms of WFM audio. A callback at the end of the entire block held enough pending frames to reject the next block. The live queue now budgets 250 ms at the selected speaker rate and schedules blocks longer than 100 ms in units of at most 20 ms. The renderer releases credit after playback. An empty queue can accept one oversized offline block. Explicit frame limits keep their original scheduling behavior.

The queue regression simulates 35 ms of outstanding playback, varying block sizes at 225,001 and 240,000 S/s, and 44.1, 48 and 96 kHz stereo output. A separate stall check verifies rejection and recovery under backpressure.
