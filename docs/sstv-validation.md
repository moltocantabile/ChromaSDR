# Robot 36 reception checks

ChromaSDR decoded one 320×240 color frame from each of two archived radio receptions. The ISS image shows **NA1SS** below a wide band of interference. The ARISSat-1 image shows **RS01S**, the satellite and Earth. Both PNGs retain the received noise. These checks start from archived receiver audio. They do not establish live SSTV reception on the local RTL-SDR or Pluto.

## Local receiver check

From the repository root, run the [Robot 36 source](../scripts/sstv-gui-replay.py) with Python and NumPy through `uv`.

```bash
uv run --python 3.12 scripts/sstv-gui-replay.py
```

1. Choose **Connect Radio… → rtl_tcp**. Enter `127.0.0.1`, port `19536`, 145.800 MHz and 1.024 MS/s. The source also supports 2.048 MS/s. Leave LO trim at 0 ppm.
2. With one VFO, choose **Mode → SSTV** and press **Start** if needed. The speaker can stay muted.
3. Watch for the Robot 36 header, then 240 lines in 36 s. The 320×240 image should show four vertical bars in red, green, blue and white order. Use **Save PNG…** to keep the image or **Return to FM** to continue listening.
4. To repeat immediately, stop and restart reception or tune away and back. The source sends blank I/Q at other frequencies. Press Control-C in Terminal to end the source.

The loopback server produces synthetic FM at 4.5 kHz deviation with 2 s of carrier, a 0.91 s header, the image and 3 s of carrier per loop. It binds only to the Mac’s loopback address. No radio is required.

## App results on 18 December 2026

A live Pluto receiver entered SSTV, waited for Robot 36 sync and returned to FM. The local rtl_tcp source at 1.024 MS/s produced a complete 240-line image with the expected color order when both panes stayed fixed. Adding a pane during reception exposed a decoder reset. The decoder now consumes I/Q independently of the window and retains the latest progress update and completed image. On retest, adding a second pane at line 6 and editing its transmitter settings during reception yielded all 240 lines with no resets.

## Reproduce the images

Run from the repository root on macOS with the Swift command-line tools.

```bash
scripts/sstv-replay.sh
```

The [script](../scripts/sstv-replay.sh) downloads seven files totaling 5.35 MB over HTTPS. It caps each transfer, checks exact byte counts and SHA-256 digests before conversion, and removes the temporary files on exit. For offline replay, pass a directory containing the seven originals under their published filenames.

```bash
scripts/sstv-replay.sh /path/to/originals
```

Both paths write the two decoded images to `dist/validation/sstv/iss.png` and `dist/validation/sstv/arissat.png`. The directory is ignored by Git. The default package tests need no recordings or network access.

## Recordings and independent references

- [DD1US](https://www.dd1us.de/spacesounds%203b.html) received the ISS on 145.800 MHz FM at 13:35 UTC on 4 August 2009. The [complete WAV](https://www.dd1us.de/sounds/ISS_2009-08-04_13-35UTC_DD1US_no2.wav) and [published JPEG](https://www.dd1us.de/images/ISS_2009-08-04_13-35UTC_DD1US_no2.jpg) cover the same reception. The [shorter WAV](https://www.dd1us.de/sounds/ISS_2009-08-04_13-35UTC_DD1US_no1.wav) lasts 19.072 seconds and must produce no frame.
- [R4UAB](https://r4uab.ru/satellite-audio/) published the 257.149 s [ARISSat-1 MP3](https://r4uab.ru/content/uploads/2017/04/ARISSat-1.mp3). [DK3WN](https://www.dk3wn.info/wp/satelliten/arissat-1/) documents the RS01S downlink on 145.950 MHz FM and published a [matching scene](https://www.dk3wn.info/images/arissat_sstv_no1.jpg). The two archives identify the same picture. They do not establish a shared reception time.
- [SSTV Signal Desk](https://sstv.org.uk/docs/modes/detail/robot-r36/) provides an independently generated [FLAC](https://sstv.org.uk/samples/modes/robot-r36/sample.flac) and [source color chart](https://sstv.org.uk/samples/modes/robot-r36/test-card.png). This synthetic signal checks detail and color order against a known input.

## Results on 18 December 2026

Apple's `afconvert` produced mono 48 kHz PCM. The [tests](../Sources/ChromaSDRTests/SSTVTests.swift) stream it through `WAVPlaybackReader`, synthesize centered FM I/Q at 5 kHz deviation, then run the app's `SSTVReceiver` through the end of each file. A positive case requires VIS acquisition, one completion at 240 lines, correct dimensions, zero receiver resets and completion within 60 ms of the expected time. The times below mark the end of the 2,048-sample block that delivered the frame.

| Input | Previous maximum lines | Completed at | RGB correlation | Mean absolute error / 255 |
|---|---:|---:|---:|---:|
| ISS full frame | 10 | 37.9733 s | 0.6576 | 36.46 |
| ISS clearer lower region | | | 0.9624 | 11.66 |
| ARISSat-1 full frame | 179 | 126.6773 s | 0.8705 | 34.19 |
| Generated chart, full frame | 240 | 37.7173 s | 0.9448 | 11.11 |

The previous decoder at `11bc6d2` completed only the chart, with 0.6830 correlation and 48.71 mean absolute error. Its 384-sample tone window covered about 29 luma pixels. The revised receiver uses a quadrature discriminator, a 24-sample pixel window and a pair of luma rows sharing their Cr and Cb. It follows line timing and slow frequency drift using the 9 ms sync pulse. Four consecutive missed syncs drop the frame. A damaged final separator or missing final chroma can also prevent completion.

Correlation is Pearson's coefficient over all RGB channel values on a fixed grid. The 340×256 ISS reference uses column `floor(340x/320)` and row `y + 1` to skip its border. The lower-region check covers columns 24–299 and rows 110–229 of the decoded frame. The full-frame score includes the interference above that region. The 400×320 ARISSat-1 reference uses `floor(400x/320)` and `floor(320y/240)`. The chart uses matching pixel coordinates. No image alignment search runs in the tests.

## Impairments and processing cost

The default synthetic tests combine clock errors of +1,750 and −1,450 ppm with tone offsets drifting from +75 to −15 Hz and −65 to +13 Hz respectively. They add seeded noise, a fade and three erased sync pulses, two consecutive. Mirrored bars swap every pair of rows. Each case must recover all 240 lines with mean absolute RGB error below 12/255 at the sampled bar interiors. Other checks cover unsupported VIS codes, parity, invalid tones, truncated data, reversed chroma, reacquisition, uneven chunks, missing trailers and PNG pixels.

If a picture cuts directly into a new header, its 10 ms leader break can resemble a line sync. The decoder now checks for VIS independently while tracking rows and switches only after the new start, mode, parity and stop validate. The default tests interrupt pictures after 5, 233 and 235 rows without silence and require exactly the same image as decoding the replacement alone. A malformed header candidate inside a damaged row still allows both back-to-back pictures to finish. A separate sweep passed all 241 cut points from 0 through 240 rows.

The decoder keeps 8,192 frequency estimates (about 0.68 s), two rows of luma, two half-width chroma rows and one 230,400-byte RGB image. Each nonfinal line normally waits about 16 ms for the following sync. The last row uses the latest available chroma estimate at the right edge so a transmitter can end without a trailer.

On an Apple M5 with Swift 6.4.2, three release runs processed 353.523 s of prepared audio in 1.38, 1.21 and 1.36 s. Peak resident memory reported by `/usr/bin/time -l` was 20,545,536 bytes. Timing includes WAV reads, FM synthesis, receiver processing, reference comparisons and PNG writes. It excludes download, conversion and compilation. These figures measure offline 48 kHz replay.
