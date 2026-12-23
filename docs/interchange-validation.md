# I/Q file exchange

## Open a recording

Use **⌘O** or drop either half of a matching `.sigmf-data` and `.sigmf-meta` pair. Keep the files together with identical base names. Older ChromaSDR `.sigmf` files still open with their `.sigmf.sigmf-meta` sidecars. Extract standard `.sigmf` archives before opening a pair.

The [SigMF specification](https://sigmf.org/) describes the file layout. ChromaSDR writes version 1.2.6 and reads 1.0.x through 1.2.x. Playback needs one complex channel, one capture covering the dataset, a positive sample rate and a nonnegative center frequency. Supported datatypes are `ci8`, `ci16_le` and `cf32_le`. Metadata is limited to 4 MiB. The reader ignores annotations and optional extensions. It rejects required extensions, embedded headers and alternate dataset paths.

The player uses `core:global_index` when supplied, falling back to `core:offset` and then zero. Seeking is relative to the start of the file. The writer includes a source index for a continuously indexed stream and records the UTC start time from the host clock. Use native `.iq` to keep the gap list. Full sequential reads verify `core:sha512` when present. Seeking past zero skips that verification until the next full read from zero.

WAV-IQ uses a stereo PCM16 or float32 WAV with I on the left and Q on the right. Keep the ChromaSDR `.json` sidecar with its recording. It supplies the channel layout, center frequency and frame count.

An SDRangel RIFF WAV with one 164-byte `auxi` chunk can open as I/Q without a sidecar. The header must contain a valid local start time, a positive center frequency and a sample rate matching the WAV format. The reader leaves the original file untouched and creates no JSON. If a sidecar exists, it must validate and agree with the embedded center. A malformed or duplicate `auxi` chunk fails validation. The audio player rejects files containing `auxi` to keep baseband out of the speakers.

The WAV-IQ writer checks the RIFF size before each block. At 2.048 MS/s a file holds about 262 seconds of float32 or 524 seconds of PCM16. When the next block would exceed the limit, recording stops and saves the preceding complete blocks with their checksum and sidecar.

## Reproduce the checks

```bash
CHROMASDR_TEST_FILTER=interchange swift run ChromaSDRTests
CHROMASDR_TEST_FILTER=interchange swift run -c release ChromaSDRTests
uv run --no-cache --python 3.12 scripts/interchange-replay.py
```

The first two commands use the package alone. The optional script runs [sigmf 1.14.0](https://pypi.org/project/sigmf/1.14.0/), [SoundFile 0.13.1](https://pypi.org/project/soundfile/0.13.1/) and NumPy 2.5.5 in an isolated Python environment. Pass `--runner /path/to/ChromaSDRTests` to test an existing executable. The script creates temporary files from deterministic data, generates WAV-IQ sidecars separately, runs the Swift reader and recorder, then reopens each export in the independent reader. It removes the files on exit.

## Results on 2026-12-18

The baseline passed 17/17 package interchange tests, 5/5 external file tests and all five independent readbacks in debug and release. The related filters passed 9/9 for `IQ playback`, 1/1 for `IQ recorder` and 16/16 for `WAV playback` in both builds. After adding SDRangel support, both builds passed 19/19 interchange cases, including playback routing, both sample formats, malformed headers and conflicting sidecars.

The package checks reject invalid gap positions and bad checksums on empty recordings. A break on an empty input block survives until the next samples. The app routing test creates actual mono and stereo audio recordings and checks malformed and conflicting metadata. A reduced RIFF limit exercises finalization followed by caller cancellation and reopening in both WAV-IQ encodings.

Each external input had 131,075 complex frames at 2.048 MS/s centered on 100,000,000.25 Hz. Playback returned two 65,536-frame chunks and three final frames. A seek to frame 131,074 returned the last I/Q pair. The Swift checks also verified UTC time and source indices. The Python checks read back rate, center, format, checksums and payloads.

| File | Independent result |
|---|---|
| SigMF `ci8`, `ci16_le` and `cf32_le` | All metadata passed the reference validator. Each dataset matched byte for byte. Signed integer decoding matched the reference library with divisors 128 and 32,768. |
| WAV-IQ float32 | libsndfile 1.2.2 recovered every sample exactly. |
| WAV-IQ PCM16 | The existing ChromaSDR scale divides by 32,767. The difference from libsndfile was at most one quantization step. On export three of 262,150 words changed from −32,768 to −32,767. All others matched. |

These five checks cover library-generated files. Run `scripts/ax25-iq.sh` for a separate [SDRangel satellite recording](ax25-validation.md) with embedded metadata. Support for other vendor headers and multi-capture SigMF remains outside this playback path.
