# Receiver, recording and playback checks

Run these default tests on any supported Mac.

```bash
CHROMASDR_TEST_FILTER='recording workspace' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='receiver frequency fields' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='receiver gain and clip' swift run ChromaSDRTests
CHROMASDR_TEST_FILTER='recording library' swift run ChromaSDRTests
```

Run these checks from a graphical macOS session. Each configuration covers receiver controls, a spectrum case requiring Metal and three recording cases. [Separate filters](testing.md#control-api-and-ui) cover the Control API and transmitter.

```bash
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='receiver UI' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='spectrum UI' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='recording UI' swift run ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='receiver UI' swift run -c release ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='spectrum UI' swift run -c release ChromaSDRTests
CHROMASDR_UI_SMOKE=1 CHROMASDR_TEST_FILTER='recording UI' swift run -c release ChromaSDRTests
```

[RecordingUISmokeTests.swift](../Sources/ChromaSDRTests/RecordingUISmokeTests.swift) uses temporary simulator workspaces with device discovery disabled. The fixture shuts down the receiver and removes the workspace on success or failure.

## What the checks exercise

The storage test submits a short simulator capture through the scripting bridge and checks the I/Q and sidecar. The frequency test corrects invalid text and out-of-range center and VFO entries. [Library checks](recordings-browser.md#reproduce-the-checks) use separate temporary audio, I/Q and damaged files.

The UI tests host SwiftUI views in offscreen AppKit windows and send mouse events to the current control bounds. They need no macOS Accessibility permission.

The [receiver layout](receiver-workspace.md) test checks five pane sizes, including 319×480 and 1,020×1,840 points. It steps the center up and back, checks active-pane selection and verifies control bounds before and after toggling settings. In the 704×512 pane, **⌘F** edits check selection, restoring the tuned center on Tab and Shift-Tab, and tuning with Return or the apply button. Two more cases check the first **⌘F** after keyboard pane selection and valid and invalid numeric gain and clip edits.

The scan test uses a simulator band. It checks that clicking a result frequency leaves the receiver stopped, **Listen** stays disabled in raw mode and **Listen** in FM tunes, starts reception and enables monitoring.

The SSTV case opens **Decoders**, selects Robot 36 while stopped, starts reception, checks for progress and returns to FM without stopping the receiver. The layout case also checks WFM controls, a Mac without radios and a second pane when the only local radio belongs to the first. The empty pane offers refresh, remote connection and playback. New device discovery restores the receiver controls.

[SpectrumEventTests.swift](../Sources/ChromaSDRTests/SpectrumEventTests.swift) checks hover and exit, panning through mouse-up, and receiver tuning by click. Option-click targets the selected VFO even if Option is released before mouse-up. The test also places both markers and invokes **Tune Selected VFO** from the plot’s context menu.

One recording case inspects the library’s accessibility tree. An empty directory, a search with no results and a file in place of a directory must expose **No Recordings Yet**, **No Matches** and **Cannot Read Recordings** respectively, with no empty table.

Another opens a WFM fixture with different left and right tones. The test enables audio, selects WFM and clicks **Noise Reduction**, then **Weak FM**. Both output channels must then carry the same audible signal. Muting disables both checkboxes.

The capture and playback case runs these steps.

1. Start a 240 kS/s simulator pane and arm a single clip. Start native I/Q capture and WAV recording together with speaker monitoring off. Wait for at least one second of I/Q samples before stopping both recordings.
2. Use **Play WAV** and check that it passes the saved URL to the player callback. Stop the receiver. Verify the clip, both recordings and all three sidecars in the workspace directory. Check the I/Q digest, sample rate, recorded signal, WAV frame count and 48 kHz audio.
3. Open the same I/Q file in two players, one in each appearance. Exercise pause, rewind, play and seek. Enable playback audio independently and check that closing one player leaves the other usable. Hold the second renderer’s completion callbacks through the end of the file. A simulated output change must stop the pending audio and stay stopped until replay starts.
4. Open the recorded WAV and verify zero frames reach the renderer before **Play**. Play, pause, resume and seek to about 40% of its duration. Confirm the seek pauses playback, then resume and close while playing. Check that the explicit **Play WAV** path starts automatically and that dismissing a player during a delayed open releases the engine without scheduling audio.

Offscreen tests use silent renderers. The [107.5 MHz comparison](validation.md#listening-and-signal-attribution) describes the separate speaker and receiver checks.

## Check the running app

1. Launch `swift run ChromaSDR` in a graphical session. Press **⇧⌘O** before capturing. An empty library should show **No Recordings Yet**. Refresh with **⌘R** and close with **Done**.
2. Choose a connected radio or the [local rtl_tcp source](sstv-validation.md#local-receiver-check). Select FM, leave speaker monitoring off and press **Start**. Use **⇧⌘R** twice a few seconds apart to save WAV audio. Repeat with **⇧⌘I** for I/Q, then stop the receiver.
3. Reopen the library and enter a search with no results. Check for **No Matches** and a disabled **Open** button. Search for the VFO frequency, choose **Audio** and press Return. Check that the WAV opens paused. Mute, play, pause and seek. **Done** and refresh should preserve the selection.
4. Clear the search, choose **I/Q**, open the capture and let it reach the end. Compare the player time and queue diagnostics with the [recorded checks](validation.md#tuning-and-playback).

One risk remains unconfirmed. The player and the live audio renderer both save an explicit device selection. If two windows change devices in quick succession, a delayed renderer update could overwrite the more recent saved choice. The silent renderers keep their routes in memory, so this test does not exercise that ordering in user preferences.
