# Working on ChromaSDR

Start with [CONTEXT.md](CONTEXT.md) for the radio and session model. Read
[the handoff](docs/HANDOFF.md) before editing to check the current behavior,
test evidence and known limits. The user's current request sets the scope.

<!-- codebase-memory-mcp:start -->
For structural codebase exploration, use the installed `codebase-memory` skill.
<!-- codebase-memory-mcp:end -->

## Before editing

- Check `git status --short --branch`. Coordinate ownership of shared files,
  devices and public interfaces. The lead handles integration commits and tags.
- For changes across targets, check [the architecture](docs/architecture.md)
  and [decisions](docs/adr/). Keep radio-specific operations in adapters.
  Select controls and ranges from the device's advertised capabilities.
- For hardware tests, follow [hardware setup](docs/hardware-setup.md).
  Confirm the selected device through its driver. A USB listing alone can
  miss a radio. Use an authorized frequency and setup for live transmissions.

## Implementation rules

- Use Swift 6 strict concurrency. Handle missing values explicitly in
  production code. Prefer value snapshots, actors for device state and
  `AsyncStream` for samples.
- Keep DSP and device I/O off the main actor. Throttle UI updates and reuse
  sample buffers. Measure hot paths before adding acceleration or dependencies.
- Preserve the compact native controls, 8-point spacing, keyboard shortcuts,
  accessibility labels, and light and dark appearances. Provide a clear
  recovery action for empty and error states.
- Keep fixtures in tests and developer tools. A user with no compatible
  local device must still be able to refresh, connect remotely or play a file.
- Keep TX off until an explicit send. Validate the device, waveform, limits
  and signal path for each send, including each step of a Python sequence.
  Keep Stop available. Use bounded non-cyclic buffers for streams, detect
  stalls and enforce burst deadlines. Verify shutdown after completion,
  cancellation, disconnect, error and quit.
- Enable the RTL oscillator path only on a verified tuner. Report measured
  leakage separately from transmitter power. For the 325 MHz text link, see
  [framing and synchronization](docs/325mhz.md).

## Verify the change

1. Add focused cases for changed behavior, including failure and cancellation
   paths. Use `CHROMASDR_TEST_FILTER='substring' swift run ChromaSDRTests`
   while iterating. Run `scripts/verify.sh` for the full debug suite after
   clearing any test filter. [Testing](docs/testing.md) covers release,
   replay, offscreen UI and hardware checks.
2. Exercise interactive changes through the app controls. For pack and plugin
   changes run `scripts/build-app.sh` and test the packaged app with the pack
   enabled and disabled. Check Stop and relaunch when changing device ownership.
3. Compare weak signals on the same recording or station at comparable levels.
   Report speaker observations separately from offline audio measurements.
   For scripts, test Stop during a send and between steps, then run again.
4. Record commands, results and remaining limits. Distinguish synthetic,
   recorded and live evidence. Update [the handoff](docs/HANDOFF.md) and the
   relevant guide when behavior or verification changes. Check `git diff --check`
   and inspect staged files for local paths, serials, captures and credentials.
   Follow [the release guide](docs/release.md) for packaging and publication.
