# Settings and plugins

Press **⌘,** to open **ChromaSDR → Settings…**. In **General**, choose System, Light or Dark. Set whether new windows show the sidebar and whether new receivers show the waterfall. Initial speaker volume defaults to 70%. Audio stays off until you turn it on. **Restore General Defaults** resets these preferences.

## Choose the included packs

Open **Settings → Plugins** or **Plugins → Manage Plugins…**. The seven included packs start enabled. Switch off any packs you want to skip, then quit and reopen ChromaSDR.

| Pack | Where to find it |
| --- | --- |
| Channels | **Channels** beside Scan Band for [saved groups, ranges and schedules](receiver-workspace.md) |
| Satellite | [Satellite tracking](receiver-workspace.md#satellite-tracking) beside Start for pass predictions and Doppler correction |
| Analysis | [Analysis](receiver-workspace.md#inspect) for live RF sensing, reference traces and Activity Atlas |
| Traffic | **Decoders** for [ADS-B, UAT, AIS and VHF airband](receiver-workspace.md#traffic-and-airband) |
| Python | **Receiver → Python Console…** to [run a script](scripting.md) |
| Control | **Local Control API** in the toolbar for the [HTTP server and access token](control-api.md) |
| RTL Oscillator | [Transmitter → Radio → RTL Oscillator](duplex-ui.md#rtl-oscillator) or [Receiver → Fundamental Text…](325mhz.md) |

**Core Only** switches off all installed tools and packs. After restarting, you can still select a device, tune, demodulate and listen, use the spectrum and waterfall, scan a band, save bookmarks, record and play files, and use the I/Q transmitter. **Enable All** turns on every installed tool and pack.

Use the trash button and confirm **Remove** to take a pack out of the active installation. Its original stays inside the signed app. Choose **Reinstall** to restore a removed pack. Restart after either change. **Enable All** leaves removed packs alone.

## Install Peak Meter

Native tools run inside ChromaSDR with the app’s access to your Mac and radios. Install tools only from sources you trust. An ad hoc signature verifies file integrity and gives no assurance about the publisher.

1. In Terminal, run `Examples/PeakMeter/build.sh` from the project root. This creates `dist/PeakMeter.bundle`.
2. Choose **Plugins → Install Plugin…** or **Install Plugin…** in Settings. Select the bundle. Check its name, version, identifier and location before choosing **Install**.
3. Select a receiver pane, start reception and open **Plugins → Peak Meter**. Watch the strongest spectrum bin change as you tune.

ChromaSDR copies the tool into `~/Library/Application Support/ChromaSDR/PlugIns/`. Disable it in Settings to hide it from the menu. To replace it, remove the installed copy first, then install the new bundle. Removing the copy preserves your original file. Quit ChromaSDR to unload any code already in memory.

## Choose an extension interface

The [plugin development guide](plugin-development.md) includes a Peak Meter tutorial, the API 1 reference and a complete example of an included Swift pack.

- A [native tool](architecture.md#installable-tools) is a signed, single-file API 1 bundle. It can display the selected receiver’s spectrum in an AppKit window. See [Peak Meter](../Examples/PeakMeter) for a complete example.
- An [included pack](architecture.md#feature-packs) works with Swift types in the host. Build it with the app to add a pane, decoder controls or another service that needs those types.
- A [SoapySDR device module](hardware-setup.md#soapysdr) adds support for a radio. Install it alongside SoapySDR, then choose **Connect Radio…**.
