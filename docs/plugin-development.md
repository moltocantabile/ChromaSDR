# Developing ChromaSDR plugins

Start with the data or controls you need. ChromaSDR has two extension interfaces of its own. Radio drivers use SoapySDR’s interface.

| I want to… | Build | How people use it |
| --- | --- | --- |
| Show a measurement from the live spectrum | [Native tool](#build-peak-meter) using the API 1 C entry points and an AppKit view controller | Install a signed `.bundle` from **Plugins → Install Plugin…** |
| Add a receiver panel, integrate a decoder or run a service with a session | [Swift feature pack](#add-a-swift-feature-pack) in the source tree | Build and distribute the app with the pack, then enable it in **Settings → Plugins** |
| Support a radio or another transport | [SoapySDR module](#add-a-radio-driver) | Install the driver and use **Connect Radio…** |

For tuning, timed I/Q capture or a sequence of sends, check the [Python console](scripting.md) and [local HTTP API](control-api.md) first. They may already cover your task.

## Build Peak Meter

Use the [project toolchain](../README.md#build-and-run) and run the commands from the repository root. [Peak Meter](../Examples/PeakMeter/PeakMeter.swift) reads the strongest displayed FFT bin and shows its power and frequency. It builds independently of the host.

```sh
Examples/PeakMeter/build.sh
tool="$PWD/dist/PeakMeter.bundle"
plutil -lint Examples/PeakMeter/Info.plist
file "$tool"
codesign --verify --strict "$tool"
nm -gU "$tool" | grep 'ChromaSDR_'
```

Expect a Mach-O bundle for your Mac’s architecture and two exports, `_ChromaSDR_CreateTool_v1` and `_ChromaSDR_UpdateTool_v1`. The leading underscore comes from Mach-O. Omit it in Swift’s `@_cdecl` strings.

### Test the installer before opening the app

```sh
swift build -c release
CHROMASDR_TOOL_FIXTURE="$tool" CHROMASDR_TEST_FILTER='feature packs' \
  .build/release/ChromaSDRTests
```

Look for **PASS feature packs install, open and remove a signed native tool**. The [fixture test](../Sources/ChromaSDRTests/FeaturePackTests.swift) uses a temporary directory and private preferences. It tests duplicate IDs, disabling and re-enabling, loading both exports, detecting a modified copy and removing the installation. It leaves the original file intact. It loads native code, so use a tool you trust.

This test resolves the symbols. To exercise the actual controller and updates, use a receiver pane.

1. Start ChromaSDR. Choose **Plugins → Install Plugin…**, select `dist/PeakMeter.bundle`, review its identity and path, then choose **Install**.
2. Select an idle receiver pane and choose **Plugins → Peak Meter**. Expect the prompt to start a receiver. Click **Done** to close the sheet.
3. Start the receiver and reopen Peak Meter. The readout should show dBFS and MHz. For a hardware-free signal, use the [local paging demo](../README.md#try-it-without-a-radio).
4. Close the sheet, stop reception and reopen the tool. Check that the previous peak has cleared. If you have two panes, repeat with the other pane active.

## Make a bin spacing tool

Keep the host entry points and replace the calculation. The new tool will show the spacing between adjacent FFT bins. Build it with a different identifier so both tools can be installed together.

```sh
mkdir -p dist
work="$(mktemp -d "$PWD/dist/tool.XXXXXX")"
cp Examples/PeakMeter/PeakMeter.swift Examples/PeakMeter/Info.plist Examples/PeakMeter/build.sh "$work/"
plutil -replace CFBundleIdentifier -string org.example.chromasdr.binspacing "$work/Info.plist"
plutil -replace CFBundleName -string "Bin Spacing" "$work/Info.plist"
printf '%s\n' "$work"
```

Edit `PeakMeter.swift` in the printed directory. Keep the filename because `build.sh` uses it. Rename the class and its references to `BinSpacing` and change the initial label to “Start a receiver to measure bin spacing.” Keep `createTool` and replace the complete `updateTool` declaration, including its attributes, with this code.

```swift
@MainActor @_cdecl("ChromaSDR_UpdateTool_v1")
public func updateTool(_ context: UnsafeMutableRawPointer, _ centerHz: Double,
                       _ sampleRateHz: Double, _ bins: UnsafePointer<Float>?,
                       _ count: Int32) {
    let meter = Unmanaged<BinSpacing>.fromOpaque(context).takeUnretainedValue()
    guard bins != nil, count > 0 else {
        meter.label.stringValue = "Start a receiver to measure bin spacing."
        return
    }
    let spacing = sampleRateHz / Double(count)
    meter.label.stringValue = String(format: "%.2f Hz per bin", spacing)
}
```

In the same shell, build and run the fixture test again.

```sh
"$work/build.sh" "$work/BinSpacing.bundle"
CHROMASDR_TOOL_FIXTURE="$work/BinSpacing.bundle" CHROMASDR_TEST_FILTER='feature packs' \
  .build/release/ChromaSDRTests
```

Install `BinSpacing.bundle`. At 2.048 MS/s with 2,048 bins, the result should be **1000.00 Hz per bin**. Switch to 4,096 bins and check for **500.00 Hz per bin**. A change in center frequency alone should leave the spacing unchanged.

## Native tool API 1

### File and metadata

The [example build script](../Examples/PeakMeter/build.sh) links a single Mach-O file with `-bundle` and embeds the [property list](../Examples/PeakMeter/Info.plist) in `__TEXT,__info_plist`. The installer accepts a regular file with the lowercase extension `.bundle`, from 1 byte to 64 MiB. It rejects directories and symbolic links. Include code for the host process’s architecture.

| Embedded key | Type | Host checks |
| --- | --- | --- |
| `ChromaSDRToolAPI` | Integer | `1` |
| `CFBundleIdentifier` | String | 1–160 ASCII letters, digits, periods or hyphens. Unique among installed tools |
| `CFBundleName` | String | 1–60 characters, no control characters. Used for the menu and sheet |
| `CFBundleShortVersionString` | String | 1–24 characters, no control characters |

Use your own reverse-domain identifier when distributing a tool. Sign the final file after linking. The script uses an ad hoc signature by default and accepts a signing identity through `PLUGIN_IDENTITY`. Test the resulting bundle in the app build you intend to support.

### Entry points and ownership

The host resolves these functions by name. Both run on the main actor.

```c
#include <stdint.h>

void *ChromaSDR_CreateTool_v1(void);
void ChromaSDR_UpdateTool_v1(void *controller, double centerHz, double sampleRateHz,
                             const float *binsDBFS, int32_t count);
```

- **Create** returns an AppKit `NSViewController` with one retained reference. Swift uses `Unmanaged.passRetained(controller).toOpaque()`. The host takes ownership once. A null return displays a creation error. The host clamps `preferredContentSize` to 320–900 points wide and 80–600 points high.
- **Update** borrows the controller. Use `takeUnretainedValue()` on this path. The bins are read-only and valid until the callback returns. Copy the values you need before scheduling work elsewhere. Keep updates brief and return UI changes to the main actor.
- **Close** ends the presentation. The host manages the controller’s lifetime. API 1 has no separate destroy callback. Cancel timers and work owned by the view when it disappears. Closing a sheet leaves the native module loaded until the process exits.

### Spectrum data

[ToolView](../Sources/ChromaSDRApp/NativeTools.swift) receives the active receiver’s latest spectrum at UI cadence. A snapshot may repeat or skip intermediate spectra. The callback supplies the receiver center in Hz, complex sample rate in samples/s, and `count` powers in dBFS ordered from low to high frequency. For zero-based bin `i`, use the same convention as Peak Meter.

```swift
let hz = centerHz + Double(i - Int(count) / 2) * sampleRateHz / Double(count)
```

With an idle receiver or no display slice, the host passes zero center, zero rate, a null bins pointer and zero count. Clear stale values before returning. The interface supplies display powers only. Raw I/Q, audio, sample timestamps, device control and transmitter access require a different integration.

### Trust and updates

The [installer](../Sources/ChromaSDRApp/AppSettings.swift) inspects metadata and the signature before asking for approval. [ToolStore](../Sources/ChromaSDRApp/NativeTools.swift) copies the file to `~/Library/Application Support/ChromaSDR/PlugIns/<UUID>.bundle` and compares its metadata and SHA-256 digest with the approved file. Each open rechecks the installed copy. Choosing the tool in the [Plugins menu](../Sources/ChromaSDRApp/ContentView.swift) loads its code into ChromaSDR.

Native tools run with the app’s permissions, including its access to the Mac and connected radios. Install only trusted code. An ad hoc signature verifies integrity without identifying a publisher.

For an update, remove the installed copy in **Settings → Plugins**, quit the app to unload the old code, then reopen and install the new file. Editing the original does not update the managed copy.

## Add a Swift feature pack

An included pack shares Swift types with the host. Build them together. The following example adds a small **Readout** panel to each receiver that has a selected device. [Channels](../Sources/ChannelsPack/Registration.swift) shows how to combine a button and a status panel in a larger pack.

### 1. Declare the host contract

In [FeaturePacks.swift](../Sources/ChromaSDRApp/FeaturePacks.swift), make the following additions. The spelling `Readout` ties together the stored ID, target, file and symbol.

| Location | Add |
| --- | --- |
| `PackID` | `case readout = "Readout"` |
| `PackID.summary` switch | `case .readout: "Receiver state"` |
| `FeaturePack.Content` | `case readout(PanelFactory)` |
| `FeaturePack.Content.id` switch | `case .readout: .readout` |
| `FeaturePacks` stored properties | `private(set) var readout: FeaturePack.PanelFactory?` |
| `FeaturePacks.load` content switch | `case .readout(let panel): readout = panel` |

In [ReceiverPane.swift](../Sources/ChromaSDRApp/ReceiverPane.swift), put `FeaturePacks.shared.readout?(session)` next to `FeaturePacks.shared.channelStatus?(session)`. This routes the current pane’s session into the optional factory. Disabling the pack leaves the rest of the pane functional. The manager lists each `PackID` automatically.

### 2. Implement the pack

Create `Sources/ReadoutPack/Registration.swift` with the following contents.

```swift
import ChromaSDRApp
import SwiftUI

@MainActor
package func makeReadoutPack() -> FeaturePack {
    FeaturePack(.readout { session in
        AnyView(Text(session.phase == .receiving ? "Receiving" : "Waiting for samples"))
    })
}

@MainActor
@_cdecl("ChromaSDR_Readout_v1")
public func loadReadoutPack() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(makeReadoutPack()).toOpaque()
}
```

The factory runs on the main actor. Keep receiver state in the session and move expensive processing off the UI thread. The exported entry point transfers a retained `FeaturePack` to the host. Any incompatible change to the shared Swift contract requires updating the version in the host loader and the affected exports together.

### 3. Register both launch paths

1. In [Package.swift](../Package.swift), add `.target(name: "ReadoutPack", dependencies: ["ChromaSDRApp"]),` beside the other packs. Add `"ReadoutPack"` to the dependencies of `ChromaSDRBuiltins`.
2. In [the static registry](../Sources/ChromaSDRBuiltins/Registration.swift), add `import ReadoutPack` and `case .readout: makeReadoutPack()` in `bundledPack`. The [SwiftPM launcher](../Sources/ChromaSDRLauncher/main.swift) and tests use that registry.
3. In [build-app.sh](../scripts/build-app.sh), add `Readout` to the `for name in Channels …` list. The script links `ReadoutPack` objects against `ChromaSDRHost` with `-bundle_loader`, signs `Contents/PlugIns/Readout.bundle`, then signs the app. The [packaged host](../Sources/ChromaSDRHost/main.swift) looks up `ChromaSDR_Readout_v1` in this file at startup. Distribute the complete app with the pack.

### 4. Check registration and pane routing

```sh
CHROMASDR_TEST_FILTER='feature packs' swift run -c release ChromaSDRTests
scripts/build-app.sh
dist/ChromaSDR.app/Contents/MacOS/ChromaSDR --check-packs
```

Expect `Readout · Loaded` alongside the original packs. The check uses fresh preferences and tests every packaged module. It does not exercise a view.

Launch `swift run ChromaSDR` and the packaged app separately. Start one receiver with the [local paging demo](../README.md#try-it-without-a-radio). Check that the panel changes from **Waiting for samples** to **Receiving**, then back on Stop. With a second idle receiver selected in another pane, only the first should change. Disable Readout in **Settings → Plugins** and restart. Verify that the panel disappears and tuning still works. Re-enable it and restart before checking again.

## Add a radio driver

For a new radio, provide a module for the [SoapySDR 0.8 adapter](../Sources/ChromaSDRHardware/SoapySDR.swift). Install it in the SoapySDR module search path. For a custom installation, set `SOAPY_SDR_PLUGIN_PATH` to the module directory and `CHROMASDR_SOAPY_LIBRARY` to the absolute path of the SoapySDR runtime.

Use **Connect Radio… → SoapySDR** with `driver=<name>`, then **Read Capabilities**. Verify channel counts, antenna names, frequency ranges, sample rates and gain controls for each direction. Check native stream formats and full-scale values for integer I/Q. The [hardware guide](hardware-setup.md#soapysdr) covers receiver setup and the separate transmitter path.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Installer rejects the file | Run `file` and `codesign --verify --strict` on the final file. Check the embedded plist keys and size limit. Sign again after any change. |
| A tool installs but reports missing API 1 functions | Inspect both exports with `nm -gU`. Match capitalization and the `_v1` suffix. The installer checks metadata. The loader resolves symbols when you open the tool. |
| Loader reports an incompatible architecture or missing library | Compare `file` output for the tool and host. Inspect linked dependencies with `otool -L "$tool"` on the target Mac. |
| Menu item is missing or dimmed | Enable the installed tool and focus a receiver pane. A transmitter pane disables native tools. |
| Old readings remain after Stop | Handle null bins and zero count. Verify the controller resets on an idle update. |
| Pack works with SwiftPM but fails in the signed app | Check the build list, `Contents/PlugIns/<ID>.bundle`, the exported symbol and the returned content ID. Rebuild with the same host and run `--check-packs`. |
