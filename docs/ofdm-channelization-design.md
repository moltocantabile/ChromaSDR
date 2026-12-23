# OFDM and Wideband Channelization Design

The offline legacy 802.11a/g decoder handles unprotected OFDM beacons and probes at 20 and 30.72 MS/s. Synthetic tests cover eight rates, carrier and sampling clock offsets, chunk splits, corruption and discontinuities. [IEEE 802.11a](https://pdos.csail.mit.edu/archive/decouto/papers/802.11a.pdf#page=21) provides the legacy PHY reference. The OFDMA core accepts known allocations and now includes heuristic contiguous-allocation recovery with modulation/confidence estimates. Standards scheduling, live acquisition and the full impairment matrix below remain design targets.

## Sampling clock and carrier tracking

In the I/Q player, select **802.11a/g** to inspect a recording. The [decoder](../Sources/ChromaSDRCore/DSP/OFDM/LegacyWiFiDecoder.swift) uses pilots to separate a common carrier phase change from the phase slope across subcarriers. A running fit of that slope against symbol number estimates sample clock offset. The frame readout shows ppm after at least 16 usable symbols.

In [synthetic trials](validation.md#sampling-clock-trials), long frames decoded at four rates with offsets up to ±60 ppm. Dense 54 Mb/s recordings can play below real time.

## First Target

Legacy IEEE 802.11g, 2.4 GHz, 20 MHz, single-antenna OFDM PPDU, starting with unencrypted beacon/probe/management frames.

- 64-point FFT, 16-sample cyclic prefix, 80-sample symbols.
- 312.5 kHz subcarrier spacing; 48 data subcarriers plus pilots at −21, −7, +7, +21.
- BPSK/QPSK/16-QAM/64-QAM and 6–54 Mb/s.
- Acceptance: recover a deterministic beacon's SSID, BSSID, channel, rate, length, FCS-valid MPDU bytes, CFO/SFO, SNR/EVM, and protected-frame status.
- Do not decrypt WPA/WPA2/WPA3 traffic.

For live capture, use a receiver that can sustain at least 20 MS/s over the full channel. For repeatable tests, use deterministic 20 MS/s fixtures and 30.72 MS/s resampled variants.

References:

- [IEEE 802.11a PHY overview](https://grouper.ieee.org/groups/802/11/Documents/DocumentArchives/1999_docs/90727A-Intro%20of%2080211a%20PHY%20to%20FCC.pdf)
- [IEEE 802.11-2024](https://standards.ieee.org/ieee/802.11/10548/)
- [Accelerate vDSP FFT](https://developer.apple.com/documentation/accelerate/vdsp_fft_zip)

## Generic Pipeline

```text
IQ + continuity metadata
  → channel selection / fractional resampling
  → timing, CFO, and sample-clock acquisition
  → CFO derotation + SFO correction
  → cyclic-prefix removal
  → unwindowed Accelerate FFT
  → training/pilot estimation and tracking
  → regularized equalization
  → soft demapping to LLRs + quality metrics
  → format-specific FEC/interleaving/scrambling/payload parsing
```

Generic DSP stops at log-likelihood ratios (LLRs) and quality metrics. Carrier roles, pilots, training sequences, modulation tables, and bit ordering are format-specific.

Do not use `SpectrumAnalyzer` as the OFDM front end: it windows, removes DC, and returns power bins. Do not use the audio `Demodulator`: it decimates toward 48 kHz. Add a separate bounded off-main consumer so packet decoding cannot starve spectrum or audio.

## Continuity and Memory

Each producer assigns a complex sample index before its bounded queue (32 buffers for RTL-SDR, 64 for Pluto). Consumers compare the next expected index and reset on gaps or explicit discontinuities. The offline player splits buffers at recorded gap positions. Queue counts cannot detect losses inside the driver or ADC. Timing here is relative to the start of a stream.

Raw IQ costs 8 bytes per complex sample:

| Rate | Data rate | 100 ms queue |
|---|---:|---:|
| 2.048 MS/s | 16.384 MB/s | 1.56 MiB |
| 20 MS/s | 160 MB/s | 15.26 MiB |
| 30.72 MS/s | 245.76 MB/s | 23.44 MiB |

A 20 MHz legacy OFDM stream needs about 250,000 64-point FFTs/s. Use Float32, Accelerate, preallocated scratch, batched symbols, and a 100 ms queue cap. Provisional release gate: one decoder plus channelization, spectrum, and audio below 50% of one Apple-silicon core with no sustained queue growth.

## Wideband Separation

- RF channelization separates independent bands; OFDM FFT separates subcarriers within one signal; OFDMA scheduling separates users in a shared time-frequency grid.
- Start with full-band occupancy/energy sensing and one active decoder.
- For one or two selected bands, use complex mixing plus polyphase resampling.
- For several equal-width channels, use one polyphase filter bank and FFT per block.
- Overlapping co-channel signals need interference cancellation or MIMO; linear filtering cannot separate them.

## Modules and Fixtures

- `ChromaSDRCore/DSP/OFDM`: grid, synchronizer, clock correction, CP removal, FFT, pilot tracker/equalizer, demapper.
- `ChromaSDRCore/Protocols/IEEE80211`: preamble, SIGNAL, FEC/interleaver/scrambler/FCS, MPDU model.
- `ChromaSDRHardware`: deterministic high-rate fixture source and continuity metadata.
- `ChromaSDRFeatures`: occupancy/channel selection and scan policy.
- `ChromaSDRApp`: bounded integration and throttled snapshots.

Fixtures must specify a fixed PRNG seed, beacon bytes, training/pilot sequences, multipath, CFO, timing offset, SFO/PPM, phase noise, AWGN SNR, IQ imbalance/DC, adjacent-channel interference, and chunk splits. Expected MPDU bytes/hashes come from the fixture specification, not the decoder.

Tests: FFT tone sign/scaling, CP alignment, CFO/timing/SFO acquisition, pilot interpolation, common-phase removal, LLR signs, golden interleaver/scrambler/Viterbi/SIGNAL/CRC vectors, one-sample chunk splits, dropped-buffer invalidation, truncation, CRC failure, all-zero pilots, NaN/odd input, protected frames, adjacent-channel isolation, and faster-than-real-time decoding.

## References and Licensing

- [gr-ieee802-11 synchronization](https://github.com/bastibl/gr-ieee802-11/blob/maint-3.10/lib/sync_long.cc)
- [Pilot equalizer](https://github.com/bastibl/gr-ieee802-11/blob/maint-3.10/lib/equalizer/comb.cc)
- [Mapper/FEC structure](https://github.com/bastibl/gr-ieee802-11/blob/maint-3.10/lib/mapper_impl.cc)
- [GNU Radio PFB channelizer](https://github.com/gnuradio/gnuradio/blob/main/gr-filter/lib/pfb_channelizer_ccf_impl.cc)

The GNU Radio IEEE 802.11 code is GPL-3.0. Study algorithms and tests; do not vendor code without a licensing decision.

## Deferred

HT/VHT/HE/EHT, 40/80/160 MHz, MIMO/STBC/LDPC, Wi-Fi 6 OFDMA, LTE/NR user-plane decoding, DVB-T/ATSC/DRM, WPA decryption, association/ACK/CSMA, simultaneous co-channel decoding, and GPU channelization.
