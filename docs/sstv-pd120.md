# PD120 and Robot 36 images

ChromaSDR reads the mode identifier (VIS) at the start of each slow-scan television picture. The receiver and I/Q player use the same decoder. You can mute the speaker while decoding.

| Receive mode | VIS | PNG size | Picture time after the header |
|---|---:|---:|---:|
| [Robot 36](sstv-validation.md) | 8 | 320×240 | 36 s |
| [PD120](https://www.classicsstv.com/pdmodes.php) | 95 | 640×496 | 126.1 s |

## Receive and save a picture

1. In **Receiver**, tune one VFO to the FM signal. Choose **Mode → SSTV** or **Decoders → SSTV · Auto**. ChromaSDR centers that channel. Press **Start** if the receiver is stopped.
2. Watch for **Reading mode header**, then the mode name and line count. A preview fills in from the top after the first two rows. Check the visible rows for noise or skew while you receive the rest of the picture. The preview updates about once a second, every four PD120 rows or six Robot 36 rows.
3. At **Frame complete**, choose **Save PNG…** to export the full resolution. During the next preview, **Save Last PNG…** saves the previous complete picture. **Return to FM** restores the regular receiver view. The last complete image remains available under **Decoders**.

For a recording, press **⌘O**, open I/Q with the FM signal at the capture center, and select **Decoder → SSTV**. Start playback before the header. The same preview follows playback speed. Seeking clears it. The decoder accepts 48 kS/s to 61.44 MS/s. For a demodulated audio WAV, press **⌘O** and choose **Decode SSTV…** in the WAV player. Playback pauses while the scanner searches from the start. Use **Save PNG…** on a completed picture and **Next Image** to resume a longer recording. **Cancel** stops an active scan.

If the receiver stays on **Waiting for Robot 36 or PD120**, check the center frequency and wait for the next header. A retune, a gap in the I/Q stream or four consecutive missed sync pulses discard the unfinished picture. Only complete images can be saved.

## Send or save a picture

In **Transmitter**, choose **SSTV · Robot 36** or **SSTV · PD120**. Choose an image and check its orientation and margins in the thumbnail. To prepare a frame with no transmitter connected, expand **Save an SSTV WAV** and choose the format there.

- **Save WAV…** writes one mono 48 kHz, 16-bit frame including the mode header. The radio stays idle. Allow 36.91 seconds for Robot 36 or 127.01 seconds for PD120.
- For a [radio transmission](duplex-ui.md), choose **Continuous** and set the FM deviation. With **Loop** off the transmitter stops at the end of the image. With **Loop** on each repeat starts with a new header.

## Reproduce the ISS check

[KG4AKV’s ISS archive](https://spacecomms.wordpress.com/iss-sstv-audio-recordings/) includes two PD120 recordings from 23 July 2017 at 02:46 UTC. Use the last two tracks in the MP3 archive, labeled ARISS 20 Year. The first five tracks use PD180. Save the archive in Downloads under its published filename. From the repository root on macOS, run the following commands to extract the two tracks, convert them to mono PCM and fetch the [first](https://spacecomms.wordpress.com/wp-content/uploads/2017/11/image-01of12-2017-07-23-0246-utc-mmsstv.png) and [second](https://spacecomms.wordpress.com/wp-content/uploads/2017/11/image04.png) full-size reference images.

```bash
archive="$HOME/Downloads/ISS_SSTV_Audio_Recordings_Space_Comms_KG4AKV_mp3.zip"
dir="$PWD/dist/validation/pd120"
mkdir -p "$dir"
for i in 1 2; do
    unzip -p "$archive" "*2017-07-23*image_${i}.mp3" > "$dir/iss$i.mp3"
    afconvert "$dir/iss$i.mp3" "$dir/iss$i.wav" -f WAVE -d LEI16@48000 -c 1 --dither 0
done
images=https://spacecomms.wordpress.com/wp-content/uploads/2017/11
curl -fLsS "$images/image-01of12-2017-07-23-0246-utc-mmsstv.png" -o "$dir/ref1.png"
curl -fLsS "$images/image04.png" -o "$dir/ref2.png"
CHROMASDR_PD120_AUDIO_DIR="$dir" CHROMASDR_TEST_FILTER='SSTV PD120' swift run ChromaSDRTests
```

The [replay tests](../Sources/ChromaSDRTests/SSTVTests.swift) read the WAVs at 48 kHz, synthesize centered FM I/Q at 5 kHz deviation and stream it through the [receiver](../Sources/ChromaSDRCore/DSP/SSTV/SSTVReceiver.swift) to EOF. Look for `decoded-1.png` and `decoded-2.png` in the same directory. The default tests use generated color bars and cover bad parity, incomplete scans and switching to Robot 36.

## Recorded audio results

Each recording produced 124 preview updates and one 640×496 frame with zero decoder resets. The first preview contained two rows and the last contained 494. Completion time includes the lead-in to the image and runs to the end of the block that delivered line 496.

| Track | Image detail | Completed at | RGB correlation | Mean absolute error / 255 |
|---|---|---:|---:|---:|
| 1 | First meeting, November 1996 | 132.1387 s | 0.9911 | 6.34 |
| 2 | Surrey group photo, July 1998 | 129.6213 s | 0.9646 | 10.23 |

The table uses the macOS conversion above. The tests compare every RGB channel at matching pixel positions against the published PNGs, requiring Pearson correlation of at least 0.93 and mean absolute error of at most 16. A second conversion with FFmpeg gave correlations of 0.9910 and 0.9651 and mean errors of 6.37 and 10.16. Local over-the-air PD120 reception remains unverified.
