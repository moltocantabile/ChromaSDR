# Recording library

Choose **Recordings** in the sidebar or press **⇧⌘O**. The library lists the recordings in the active workspace, newest first. The normal app stores captures in `~/Library/Application Support/ChromaSDR/Recordings/`. Restarting the app leaves this library intact.

- Search by filename, format, mode or frequency. For example, `100.05 MHz`, `100050 kHz` and `100050000` find the same tuned frequency. **Audio** selects demodulated WAVs. **I/Q** includes native captures, clips, SigMF datasets and WAV-IQ.
- Select an item and press **Return** or double-click to open its player. **Done** in the player returns to the list. WAV audio opens paused so you can check the volume and output device before pressing **Play**. **Play WAV** in the receiver starts the last recorded WAV immediately.
- Choose **Show in Finder** to locate the dataset. Keep its sidecar alongside the data when moving or copying a capture. Use **⌘O** or drop a file on the receiver window to open a recording elsewhere.
- If a capture finishes while the library is open, use **Refresh recordings**. The browser skips hidden files, links, partial I/Q data and app-created audio files still waiting for their JSON. A damaged recording appears under **All** with an explanation and can still be revealed in Finder.

For a recorded WAV the list shows the selected VFO’s frequency and mode when available. I/Q entries use the receiver center. Each entry shows the size of the data file alone. Metadata and headers are read in the background. A listing does not verify the sample payload. Full sequential I/Q playback checks the digest when available.

Either half of a [SigMF pair](interchange-validation.md) opens with **⌘O**. The list represents each pair once. ChromaSDR WAV-IQ captures require a matching JSON sidecar even at ordinary audio sample rates. A supported [SDRangel WAV](interchange-validation.md#open-a-recording) carries its own `auxi` header and opens as I/Q. Ordinary audio WAVs can open without JSON.

In the I/Q player, choose **Decoder → AX.25** for 1,200 baud FM packet traffic at the recording center. Switching decoders rewinds and pauses the recording. Press **Play** to start decoding. The packet panel counts all verified packets and shows the most recent 64, newest first. Decoding works with the speakers off and is independent of speaker mode and playback speed. See the [NO-84 replay](ax25-validation.md) for a recorded example.

In **WAV Playback**, choose **Decode SSTV…** to scan audio from the beginning and [save Robot 36 or PD120 pictures](sstv-pd120.md). The scanner uses a separate cursor and leaves the player paused at your listening position.

## Tune across an I/Q recording

Open the recording with **⌘O**. Enable **Audio**, choose a mode and set **Rate** to **1×**. Click a station in the spectrum or enter its frequency in MHz and press **Return**. While the field has focus, **↑** and **↓** move by 10 kHz in WFM and 1 kHz in the other audio modes. Hold **Shift** for ten steps. The marker follows the selected frequency. **Center** tunes back to the recorded center. The recording’s sample rate determines the full span. Stations near the edges can lose part of their bandwidth.

In **WFM**, the player shows mono or stereo, the RDS programme identifier (PI), station name (PS) and RadioText (RT). Allow time for complete groups to arrive. Seeking and changing frequency clear the previous station. For a short capture, tune first and return to the start to give the decoder the entire passage.

The audio tuner also works when comparing different filters. Separate decoders such as AX.25 continue to use the recording center.

## Compare Weak FM audio

1. Press **⌘O** and open an I/Q recording that includes a broadcast FM station. For SigMF, keep the data and metadata files together and select either one.
2. Enable **Audio**, select **WFM** in the audio mode menu and set **Rate** to **1×**. Tune to the broadcast and start at a low volume.
3. Turn on **Weak FM**. It uses the receiver’s narrower FM filter and mono sound. The switch starts off in each player.
4. Turn on **Noise Reduction** to apply the receiver’s default settings. This switch also works in regular WFM. Toggle it while playing or seek back to compare the same passage twice.
5. With both switches on, try **Music**. Listen for hiss between notes and check the sound of drums and consonants. Replay the same bars with Music off. These controls leave the original I/Q unchanged.

The [107.5 MHz field check](validation.md#outdoor-fm-and-integrated-receiver-checks) includes the capture settings and comparison frequencies.

## Reproduce the checks

```bash
CHROMASDR_TEST_FILTER='recording library' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='interchange' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='recording UI' swift run -c release ChromaSDRTests
```

The library checks use temporary files from the actual I/Q and audio recorders, plus a legacy SigMF fixture. They verify format routing, sidecar handling, filtering, creation dates, stable ordering and isolation of broken files. The [native recording test](recording-ui-validation.md) uses silent renderers to check opening, playback and dismissal.
