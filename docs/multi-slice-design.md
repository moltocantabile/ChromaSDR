# Multi-Slice VFO Design

Status: implemented and validated with deterministic tests, release simulator stress, and a live RTL-SDR two-slice run on 2026-12-16; long soak remains open.

## Implemented architecture

Multi-slice is DSP fan-out inside the existing receiver session. One `ReceiverSession` remains the sole `SDRDevice` owner, with one indexed stream consumer, one IQ-correction pass, one FFT, and one raw IQ recorder. Two independent demodulators receive the same corrected full-span buffer; only the selected slice feeds the single audio output, WAV writer, and UDP sink.

## Initial safe bounds

- Each independent receiver has its own demodulator budget.
- Up to two slices on each independent receiver. A paired transmitter shares the Pluto owner.
- Two slices limited to ≤3.2 MS/s initially; 30.72 MS/s Pluto stays single-slice until shared channelization is measured.
- SSTV and Transmitter mode each need a single VFO.
- Full-span IQ capture and clips remain unchanged and record once.

## Core additions

- `VFOSliceConfiguration`: ID, center frequency, mode, squelch, optional NFM configuration.
- `VFOSet`: one/two slices, selected slice, atomic add/remove/select/update validation.
- `MultiSliceCapacity`: workspace/session/rate bounds.
- Optional `tunedFrequencyHz` on `Demodulator.process`/`processNFM`; nil preserves the current path exactly.
- Complex NCO frequency translation with continuous phase and reset on retune/rate/gap/mode change.
- `VFODemodulatorBank`: one stateful `Demodulator` per stable slice ID; selection changes reset nothing.

## App integration

1. Core VFO types/tests landed with no behavior change.
2. `Demodulator` supports offset translation behind a nil default.
3. `VFODemodulatorBank` keeps one stateful demodulator per stable slice ID.
4. `ReceiverProcessor` moved to Features and converted to a bank with a one-slice compatibility initializer.
5. `ReceiverSession` defaults to one slice and separates RF hardware commits from VFO-only changes.
6. Selected-slice WAV metadata and generation-safe `AudioOutput.flush()` are implemented.
7. VFO selector/add/remove/tune controls and workspace capacity guards are implemented.
8. Workspace audio activation is strictly serial.
9. Release simulator stress at 2.048 MS/s completes with zero gaps/drops; the 3.2 MS/s cap remains in place.

## Lifecycle rules

- VFO-only changes never call `SDRDevice.update`.
- RF center/rate/PPM changes finalize capture/WAV, update hardware, then reset all slice DSP.
- Selection change finalizes the old WAV, flushes audio, switches selected slice, and resumes if enabled.
- Nonselected slice changes do not interrupt selected audio.
- Gaps/disconnect reset all slices and stop the physical session.
- Raw IQ remains full-span and upstream of slice fan-out.

## Required tests

- VFO set validation/capacity and atomic failure.
- Two offset AM/FM tones demodulate independently.
- Per-slice modes, squelch, CTCSS/DCS, filter/DSP state.
- Split-buffer equivalence and oscillator phase continuity.
- Retuning A leaves B identical to a control bank.
- Selection change resets nothing and only selected audio reaches the renderer.
- Indexed gap/discontinuity matches a fresh bank.
- WAV sidecar records selected VFO frequency/mode/squelch; legacy sidecars still decode.
- Stress reports processing p99/max, IQ gaps, audio drops, and memory.

## Validation evidence

- 12 VFO-focused tests and 7 receiver-processor tests pass.
- Release two-slice stress at 2.048 MS/s processes 192/192 frames per slice with zero discontinuities/drops; bank p99 is 0.363 ms and max is 15.159 ms including startup.
- Live RTL-SDR two-slice stress at 2.048 MS/s processes 189/189 frames per slice with zero discontinuities/drops; bank p99 is 10.369 ms. A one-second script smoke also passes with uppercase `RTLSDR` normalization.
- Debug live two-slice is throughput-limited; release is the supported live validation configuration.
- Selection changes finalize WAV and flush stale audio without resetting either demodulator.
- Nonselected retunes leave selected PCM bit-identical.

## Why not more device sessions

The current adapters expose one long-lived stream per started device. Multiple iterators would complicate dropping/backpressure and could duplicate capture/FFT/audio. A serial bank preserves ownership, ordering, shutdown, and bounded memory. Shared CIC/channelization is the future high-rate optimization if profiling requires it.
