# Transmitter safety review

## Implementation and test scope

The [Transmitter pane](duplex-ui.md) controls one continuous stream or finite burst at a time. Each send checks the device, configuration, waveform, digital peak and hardware gain. The [streaming checks](validation.md#real-pluto-and-rtl-sdr) cover Stop, end of file, switching to Receiver and quitting during transmission. The backend owns the process lease, buffer lifetime, watchdog, concurrent shutdown, termination hook and TX-off report. See the [current engineering decision](adr/0003-receive-only-boundary.md) for the interaction contract.

Earlier hardware tests used a separate arming step. Those results document the versions tested. The current controls and [hardware guide](hardware-setup.md#transmitter) describe the direct-send path.

The [December 18 Duplex Lab checks](validation.md#duplex-lab-on-pluto) verified shutdown after each of two independently armed 1.5001 GHz tones. Pluto’s receiver measured +57.0 and +58.9 dB. The [external RTL-SDR check](validation.md#independent-tone-check) found no sustained tone above threshold. Output power remains uncalibrated.

## Archived design review of 2026-12-15

The remainder of this review records findings and proposals for `fa0958edc93b6580713f332a53e11c6a1266fe1c`. That revision had a simulated duplex state machine and lacked a Pluto TX backend. File and line citations in the archived review refer to that revision. See the [current architecture](architecture.md#transmission-lifecycle) for the implemented control flow.

- The Swift adapter could mistake a libiio 1.x error pointer for a valid object.
- The prototype transmitter mixed the libiio high-level `iio_stream` API with low-level block/buffer-stream calls. ADI's migration guide says this is invalid.
- The policy accepted any nonzero validation UUID, even without a successful loopback validation.
- The policy trusted waveform metadata, lacked a monotonic watchdog, and did not bind consent to the physical device or exact RF setup.
- Normal app termination lacked a synchronous TX kill hook.

## Evidence at `fa0958e`

| Area | Evidence | Safety meaning |
|---|---|---|
| Duplex policy | `DuplexPolicy.swift:14–73` | Checks conservative metadata limits. It does not touch hardware. |
| Duplex state model | `DuplexSimulator.swift:21–176` | Tracks state and records a modeled kill order. It emits no I/Q or RF. |
| Permit and consent types | `TransmitConfiguration.swift:57–92` | Consent is a session/device/boolean; permit bindings are internal to Core. |
| Pluto adapter | `Pluto.swift:281–340` | Opens only `cf-ad9361-lpc` RX channels `voltage0` and `voltage1`. It has no TX channel, TX buffer, DDS, or transmit method. |
| Proposed API | `duplex-video-design.md:5–34` | Design only. No `DuplexSDRDevice` implementation exists. |
| Existing tests | `DuplexTests.swift:68–266` | Thirteen model tests cover transitions, limits, expiry, binding mismatch, and modeled kill ordering. They do not exercise libiio or RF. |

The baseline handoff reports 126/126 tests, including 13 duplex tests, and explicitly says no TX backend or Python command exists (`HANDOFF.md:46–53`). No hardware was opened and no transmit command was run for this review.

## Official API facts that govern the design

### 1. libiio 1.x uses pointer-encoded negative errors

The [libiio 1.x migration guide](https://analogdevicesinc.github.io/libiio/main/migration/#error-handling) says pointer-returning functions return an error encoded into the pointer and callers must use `iio_err`; `errno` is not the error channel. The official [`iio.h`](https://github.com/analogdevicesinc/libiio/blob/main/include/iio/iio.h) implements `iio_err` as:

```c
return (uintptr_t)ptr >= (uintptr_t)-4095 ? (int)(intptr_t)ptr : 0;
```

The reviewed Swift implementation treated pointer values `1...4095` as errors (`Pluto.swift:179–188`). That is the opposite of the official encoding. A failed `iio_create_context`, `iio_buffer_create_stream`, or `iio_stream_get_next_block` can therefore be treated as a valid pointer and dereferenced.

Every pointer-returning libiio call in a future TX path must be checked with the equivalent of `iio_err` before use. Integer-returning calls must be checked for a negative result. Do not check `errno`.

### 2. The high-level stream API and low-level block API must not be mixed

The [migration guide](https://analogdevicesinc.github.io/libiio/main/migration/#optional-high-level-data-streaming-api) states that `iio_stream` is a helper built on the queue API. When it is used, callers must not directly call `iio_block_enqueue`, `iio_block_dequeue`, `iio_buffer_stream_start`, or `iio_buffer_stream_stop`; the stream manages those internally.

The official [`stream.c`](https://github.com/analogdevicesinc/libiio/blob/main/stream.c) shows the actual behavior:

- The first TX `iio_stream_get_next_block` returns block 0 without starting the hardware.
- The next call enqueues the previous block, starts the buffer stream, and manages block ownership.
- `iio_stream_cancel` cancels the underlying buffer stream.
- `iio_stream_destroy` dequeues blocks, destroys them, stops the buffer stream if enabled, and closes it.

A prototype created an `iio_stream`, obtained a block and called `iio_block_enqueue`, `iio_buffer_stream_start`, `iio_block_dequeue`, and `iio_buffer_stream_stop`. That sequence is not a supported libiio 1.x lifecycle.

The [buffer API documentation](https://analogdevicesinc.github.io/libiio/main/api/c/buffer/) also says `cyclic=true` repeats the block on the hardware output until the buffer is cancelled or destroyed. A future ChromaSDR TX path must always pass `cyclic=false`; a host crash must not leave a repeating carrier.

### 3. Cancellation and destruction are separate operations

The official [`buffer.c`](https://github.com/analogdevicesinc/libiio/blob/main/buffer.c) shows that `iio_buffer_stream_cancel` stops and flushes the worker and invokes the backend cancel operation. `iio_buffer_stream_stop` disables the hardware buffer and stops the worker. They are not interchangeable.

The official [`stream.c`](https://github.com/analogdevicesinc/libiio/blob/main/stream.c) also shows that `iio_stream_destroy` can block in `iio_block_dequeue` before it stops and closes the buffer stream. A pending `iio_stream_get_next_block` must be unblocked with `iio_stream_cancel` before destroy. Destroy must not run on the main actor or on an unbounded termination path.

### 4. Context I/O can be bounded

The [context API](https://analogdevicesinc.github.io/libiio/main/api/c/context/) provides `iio_context_set_timeout`. A positive value bounds I/O operations; zero selects the backend default and `-1` waits indefinitely. The current adapter creates a context with default parameters and never sets a timeout (`Pluto.swift:191–193`). A future TX context needs a finite timeout before any stream or attribute operation.

### 5. Pluto TX attributes and sample format

ADI's [AD9361 driver documentation](https://wiki.analog.com/resources/tools-software/linux-drivers/iio-transceiver/ad9361?do=export_raw) defines:

- `ad9361-phy`, output channel `voltage0`: TX1 control.
- `ad9361-phy`, output channel `altvoltage1`: TX LO frequency.
- `out_voltage0_hardwaregain`: TX attenuation/gain, range `0` to `-89.75` dB in `0.25` dB steps.
- `out_voltage_sampling_frequency`, `out_voltage_rf_bandwidth`, and `out_voltage0_rf_port_select`: TX rate, bandwidth, and port.
- `ensm_mode`: FDD/TDD state-machine control.

The official [AD9361 streaming example](https://github.com/analogdevicesinc/libiio/blob/main/examples/ad9361-iiostream.c) identifies the TX streaming device as `cf-ad9361-dds-core-lpc`, with output channels `voltage0` and `voltage1`, and the TX LO as `altvoltage1`.

The ADI [Pluto transmit guide](https://wiki.analog.com/university/tools/pluto/users/transmit) says the DAC accepts 12-bit two's-complement I/Q data supplied in 16-bit words with the low four bits discarded. TX samples are therefore signed 16-bit, 12-bit-left-justified values: `-2048...2047` shifted left four bits, or `-32768...32752`. The guide also says dBFS/ADC values are not calibrated dBm.

### 6. External attenuation remains mandatory

The same ADI guide says `-10` dB internal attenuation is sufficient for a direct Pluto TX-to-RX loopback, but ChromaSDR's proposed policy is stricter: `-40` dB default internal attenuation, at least 20 dB internal attenuation (`hardwaregain <= -20`), waveform peak at or below `-10` dBFS, and at least `30` dB declared external attenuation. Keep that stricter policy. Software attenuation and dBFS do not replace a physical pad, and no software can guarantee RF-off after power, USB, firmware, or host failure.

## Original implementation findings

### 1. Fix libiio pointer-error decoding

- **What this is:** `IIOLibrary.check` is the common guard for libiio pointers (`Pluto.swift:179–188`).
- **Problem:** It recognizes `1...4095` as errors, while libiio 1.x encodes negative errors near the top of the pointer address range. An error pointer can reach `iio_block_start`, `iio_device_find_channel`, or `iio_context_destroy` as if it were valid.
- **Fix:** Implement the exact `iio_err` range check, or bind an exported equivalent if one is available. Add tests with representative encoded errors such as `-EIO`, `-EINVAL`, `-ENOMEM`, and `-ETIMEDOUT`. Check `iio_block_start` and `iio_block_end` before pointer arithmetic or `memmove`.
- **If we skip it:** A libiio failure can crash the process or corrupt memory during the exact error path that is supposed to make TX safe.

### 2. Replace the mixed TX lifecycle with one legal libiio API model

- **What this is:** The design's kill sequence says to cancel/stop buffers and destroy blocks/streams (`duplex-video-design.md:32`).
- **Problem:** The prototype mixed `iio_stream` with low-level enqueue/start/stop/dequeue calls. ADI explicitly declares that invalid. The design also does not say which legal call performs the TX stop.
- **Fix:** For the first hardware implementation, use the low-level block API for TX so the stop is explicit: `iio_buffer_open` → create blocks → `iio_block_enqueue(..., cyclic: false)` → `iio_buffer_stream_start` → `iio_buffer_stream_stop` → dequeue/destroy blocks → `iio_buffer_close`. RX may keep the existing high-level stream. If high-level TX is chosen instead, use only `iio_buffer_create_stream`, `iio_stream_get_next_block`, `iio_stream_cancel`, and `iio_stream_destroy`; never call the low-level controls on that stream.
- **If we skip it:** TX may not start, may not stop, or may leave block ownership undefined. A cleanup call can block while RF is still active.

### 3. Issue permits only from the hardware backend after real validation

- **What this is:** `arm` accepts a validation UUID and rejects only the all-zero UUID (`DuplexSimulator.swift:59–102`).
- **Problem:** Any caller can invent a nonzero UUID. The simulator can also create a permit for a descriptor whose transport is `.pluto`. The permit type alone does not prove that a hardware backend issued it or that loopback validation passed.
- **Fix:** Add a hardware-issued, one-shot permit after successful preflight and validation. Bind it to the backend instance, physical URI and serial, session generation, exact configuration and readback, waveform digest and sample count, validation-report digest, consent digest, policy version, and a monotonic expiry. A simulator permit must be rejected by every hardware backend. Use a separate restricted validation permit for the low-level validation burst; do not make normal permits depend on a caller-supplied UUID.
- **If we skip it:** Stale, forged, or unvalidated permits can authorize RF, and the normal permit/validation flow is circular.

### 4. Make consent describe the actual experiment

- **What this is:** `TransmitConsent` contains only session ID, device ID, and an external-attenuation boolean (`TransmitConfiguration.swift:57–70`).
- **Problem:** It does not acknowledge cable-only operation, the pad value, the exact frequency/rate/waveform, or the device serial. It can be reused for a different RF setup in the same session.
- **Fix:** Require a fresh explicit UI consent for each validation or TX burst. Show and bind the physical device identity, cable-only warning, external attenuation value and pad identifier, TX/RX configuration, waveform digest, duration, policy version, and expiry. Do not persist or auto-renew consent. Any configuration change invalidates it.
- **If we skip it:** The operator can consent to one setup while the software transmits another.

### 5. Validate the full hardware attenuation range and readback

- **What this is:** Policy validation checks only that attenuation is finite and `<= -20` (`DuplexPolicy.swift:53–60`).
- **Problem:** Values such as `-1000` dB pass policy but are outside the AD9361 range. The policy also does not enforce the `0.25` dB step or prove what the hardware accepted.
- **Fix:** Validate `-89.75...-20` dB and the supported step. Keep `-40` dB as the default. Write attenuation while TX is stopped, read it back, and fail closed on missing or mismatched readback. Use `-89.75` dB as the kill-switch attenuation and verify it when the device is reachable.
- **If we skip it:** Configuration can fail after partial setup, or the software can believe it applied a safe value that the hardware did not accept.

### 6. Bind and validate real samples, not metadata alone

- **What this is:** `TXWaveform` stores only ID, sample rate, declared peak, and declared duration (`TransmitConfiguration.swift:3–20`).
- **Problem:** No code verifies actual sample count, finite samples, clipping, byte order, or the declared peak. A future caller could provide different sample bytes with the same metadata.
- **Fix:** Use an immutable waveform with exact sample bytes or a content digest, exact complex-sample count, sample rate, computed peak, and duration. Require `sampleCount == durationSeconds × sampleRate` within a documented rounding rule. Reject NaN/Infinity, samples above the peak ceiling, count overflow, partial I/Q pairs, and cyclic operation. Test signed 16-bit little-endian, 12-bit-left-justified conversion, including `-2048 → -32768` and `2047 → 32752`.
- **If we skip it:** The power and duration limits can be bypassed by the actual sample data.

### 7. Use a monotonic watchdog that covers the whole burst

- **What this is:** Permit time is supplied by the caller, and `transmit` checks only `now < expiresAt` (`DuplexSimulator.swift:83–125`).
- **Problem:** A one-second waveform can start one millisecond before permit expiry and run past it. Wall-clock changes can extend or shorten a permit. There is no watchdog that stops an active burst, and libiio calls have no finite context timeout.
- **Fix:** Use `ContinuousClock` or `mach_absolute_time`. Require enough permit time for the complete burst plus a guard interval. Start an independent watchdog before the first TX-enabling operation, with deadline `min(permit.expiresAt, burstStart + duration + guard)`. Set a positive libiio context timeout. The watchdog must call the same synchronous kill switch as Stop, not merely cancel a Swift task.
- **If we skip it:** A stalled producer, blocked C call, or clock change can leave TX active beyond the authorized window.

### 8. Make the kill switch real, idempotent, and valid after partial setup

- **What this is:** The simulator records seven kill steps only when `isTXOff` is false (`DuplexSimulator.swift:160–170`).
- **Problem:** Configuration and arming are supposed to emit no RF, but a future implementation may still set TX LO, DDS, rate, or attenuation before `transmit` flips `isTXOff`. An error during that setup currently skips the modeled kill sequence. The model performs no hardware operations.
- **Fix:** Track “TX hardware may be active or partially configured” separately from “a burst started.” Run the kill sequence on every configuration, arming, validation, transmit, stop, cancellation, error, disconnect, watchdog, and termination path after TX hardware is touched. Continue cleanup after individual failures and report TX-off as unverified if stop, DDS-off, or attenuation readback fails.
- **If we skip it:** A failed setup can leave DDS or a residual carrier enabled even though no burst was ever marked active.

### 9. Add capability preflight and fail-closed readback

- **What this is:** The current descriptor checks RX channels only (`Pluto.swift:195–217`).
- **Problem:** Nothing proves that the attached Pluto firmware exposes the expected TX device, output channels, TX LO, DDS controls, output buffer, sample format, or FDD mode.
- **Fix:** Before consent, resolve `cf-ad9361-dds-core-lpc`, TX `voltage0`/`voltage1`, `ad9361-phy` TX `voltage0`, TX `altvoltage1`, and DDS `altvoltage0...3`. Verify the TX buffer is an output buffer, sample size is four bytes for I/Q, channel format is signed 16-bit with 12 valid left-justified bits, required attributes exist, and the reported model/firmware are supported. Configure RX first, then TX while attenuated and DDS-off. Read back LO, rate, bandwidth, port, attenuation, ENSM mode, and DDS state. Any missing capability or mismatch is NO-GO.
- **If we skip it:** The app can arm a device that cannot safely perform the requested operation.

### 10. Add ownership and termination integration

- **What this is:** Device ownership is currently a UI/session concern; the app has no termination delegate (`ChromaSDRApp.swift:4–22`).
- **Problem:** Two sessions can target the same URI through different managers, and normal app quit has no guaranteed synchronous TX cleanup. `deinit` is not a safety mechanism.
- **Fix:** Add a process-wide lease keyed by physical serial and URI. Acquire it before opening the context; deny RX-only/duplex overlap and duplicate contexts; release it only after kill and context destruction. Add `applicationWillTerminate` and workspace shutdown hooks that call the synchronous kill switch. Add SIGINT/SIGTERM handling for any CLI validation harness. Keep cleanup off the main actor and bounded.
- **If we skip it:** App quit or a second session can leave TX active or race two libiio owners.

**Verdict: fix 1–10 first.**

## Required synchronous kill-switch ordering

Use one serialized, idempotent kill path. The first action must be an atomic “killed” flag that prevents new TX work and invalidates the permit. Do not await the producer before quench. Do not make the kill switch an async actor hop.

For the recommended low-level TX API, the order is:

1. **Invalidate authority.** Set the killed flag, clear the active permit/consent, and record the session generation and reason.
2. **Cancel software producers.** Cancel the TX producer and watchdog tasks. Do not wait for them yet.
3. **Cancel blocked libiio work.** Call `iio_buffer_stream_cancel` to unblock pending block operations.
4. **Stop the hardware buffer.** Call `iio_buffer_stream_stop`. Record a negative result; continue cleanup.
5. **Release owned blocks and the buffer stream.** Dequeue only blocks owned by this session, destroy each with `iio_block_destroy`, then call `iio_buffer_close`. Never free the device-owned `iio_buffer` itself.
6. **Disable independent DDS outputs.** Write `raw=0` to `cf-ad9361-dds-core-lpc` `altvoltage0`, `altvoltage1`, `altvoltage2`, and `altvoltage3`. Do not suppress write failures.
7. **Apply maximum attenuation.** Write `-89.75` dB to `ad9361-phy` TX `voltage0/hardwaregain` and read it back. If a second TX channel exists, cover it too.
8. **Destroy owned masks, then the context.** Call `iio_context_destroy` only after all stream/block users are finished. Release the device lease last.

If a high-level `iio_stream` is used, replace steps 3–5 with `iio_stream_cancel` followed by `iio_stream_destroy`. Do not call low-level start/stop/enqueue/dequeue functions on that stream. Because `iio_stream_destroy` may block while dequeuing, the first hardware safety build should use the low-level API unless a bounded-stop test proves the high-level path acceptable.

Rules for every path:

- A second kill request must not repeat C calls or destroy a pointer twice.
- A failure in one step must not skip later quench steps.
- A successful return means “software commands completed,” not “RF is proven absent.” Report readback and external-measurement evidence separately.
- If cancel, stop, destroy, or readback exceeds the cleanup deadline, mark **TX-OFF UNVERIFIED**, keep the feature disarmed, and require physical power removal. Never display “safe” or “TX off” without the required evidence.
- Normal burst completion is also a kill path. Success must not leave the session armed or the buffer running.

## Permit and consent invariants for the proposed cabled test

1. Leave TX off by default and require explicit arming.
2. RTL-SDR, Python scripts, remote endpoints, and simulator permits have no hardware TX authority.
3. One physical Pluto, one process-wide lease, one libiio context, one TX owner. RX and TX in that duplex session share the context.
4. Configuration and arming emit no RF. Validation uses its own restricted, one-shot, finite-burst permit.
5. Consent is fresh, explicit, shown with the exact setup, and bound to cable-only operation plus the declared external attenuation. It is never persisted or auto-renewed.
6. A normal permit is issued only after successful validation and exact hardware readback. It is opaque, one-shot, short-lived, and bound to the backend instance, physical identity, session generation, configuration, waveform bytes/digest, validation report, consent, and policy version.
7. Any configuration, waveform, device, firmware, lease, or validation change invalidates the permit.
8. Any stop, cancellation, RX/TX error, disconnect, watchdog expiry, app termination, or failed cleanup invalidates the permit and enters the kill path.
9. There is no automatic retry, re-arm, cyclic repeat, DDS tone API, or power escalation. A new burst requires a new consent and permit.
10. External attenuation is a physical prerequisite, not a software value that can be verified. The operator must inspect the pad and cable path before consent.

## Fault-injection test design

Use a fake libiio backend for deterministic tests. The fake must record every call and be able to block, return pointer-encoded errors, return negative integer errors, and report readback mismatches.

| Area | Injection | Required result |
|---|---|---|
| Error decoding | Return `iio_ptr(-EIO)`, `-EINVAL`, `-ENOMEM`, and `-ETIMEDOUT` from context, buffer, stream, and block calls | Error is reported; invalid pointer is never dereferenced; cleanup continues. |
| Policy boundaries | Attenuation `-19.99`, `-20`, `-89.75`, `-89.76`, NaN, Infinity; external pad `29.99` and `30`; peak `-9.99` and `-10`; duration `1.0001` and `1` | Exact boundary behavior matches policy; non-finite and out-of-range values fail closed. |
| Sample validation | NaN/Inf, clipping, odd byte count, wrong sample count, wrong rate, changed bytes with old digest | Rejected before any libiio TX call. |
| Permit authority | Simulator permit, forged permit, wrong backend/session/device/serial, replayed permit, expired permit, insufficient time for full burst | Rejected; no TX-enabling call; state becomes stopped/disarmed. |
| Consent | Missing, stale, wrong session/device, cable acknowledgment false, wrong pad value, changed configuration | Rejected; no validation or TX permit. |
| Validation | Missing report, failed tone, wrong frequency, clipping, low SNR, residual carrier, report digest mismatch | No normal permit is issued. |
| API legality | Attempt to mix `iio_stream` with low-level controls; any `cyclic=true`; more than one enqueue for a one-shot burst | Test fails at the adapter boundary. |
| Kill order | Stop, disarm, watchdog, TX error, RX error, cancellation, disconnect, and termination race each other | Exactly one ordered kill sequence; permit invalidated first; no double destroy. |
| Blocked producer | Block inside `iio_stream_get_next_block` or block I/O | Cancel unblocks it; watchdog stops hardware within the declared deadline; join is bounded. |
| Partial failures | Fail enqueue, start, stop, dequeue, block destroy, stream close, DDS write, attenuation write/readback, context destroy | Later quench steps still run; TX-off is reported unverified when quench/readback fails. |
| Timeout | Stall attribute I/O and stream destroy | Positive context timeout and cleanup deadline fire; UI never claims safe TX-off. |
| Ownership | Duplicate URI, RX-only session plus duplex session, lease conflict, conflicting external IIO tool | Second app owner is denied before context creation; an external conflict surfaces as an open failure before consent. |
| Termination | Normal quit, SIGTERM, task cancellation at every await point | Synchronous kill runs and is logged. SIGKILL/crash is not claimed as handled. |
| Format | TX channel format mismatch, wrong endian, sample size not four, non-output buffer | Preflight fails before consent. |
| Scripting/RTL | Attempt to access TX API or permit from Python or RTL-SDR | Compile-time/API boundary and runtime validation both reject it. |

Also retain the existing thirteen model tests. Add cases for a burst that starts just before permit expiry and for kill after partial TX configuration, because the current model does not cover either.

## Watchdog and termination behavior

- Use a monotonic clock. The watchdog deadline is the earlier of permit expiry and burst start plus waveform duration plus a guard interval.
- Start the watchdog before the first operation that can enable TX. Cancel it only after the kill sequence has confirmed the software stop.
- Run libiio I/O and cleanup off the main actor. Set a positive context timeout and a separate cleanup deadline.
- Normal burst completion, Stop, disarm, cancellation, RX/TX errors, disconnect, and watchdog expiry all call the same synchronous kill switch.
- Add an AppKit termination delegate and call workspace shutdown before exit. A CLI validator needs SIGINT/SIGTERM handling. Signal handlers must not allocate Swift objects or call async code; they should request the dedicated cleanup path.
- SIGKILL, a process crash, kernel panic, USB removal, firmware failure, and power loss cannot be handled by application cleanup. The finite non-cyclic burst, external attenuation, and an accessible USB power switch are the backstops.
- After disconnect or failed cleanup, TX state is **unknown**, not off. Require power removal and an external residual-carrier check before reconnecting or re-arming.

## Manual cabled loopback validation with external attenuation

For cabled validation, confirm the physical setup and follow the one-shot permit and shutdown checks below.

### Equipment and physical setup

- One supported Pluto with recorded model, serial, URI, and firmware version.
- One known-good short SMA cable.
- One externally measured or manufacturer-calibrated attenuator of at least **30 dB**; prefer 40 dB or more for initial work. Record its value, rating, and identifier.
- A USB power switch or other immediate way to remove Pluto power.
- A 50-ohm termination for any unused RF port, where applicable.
- Optional but strongly recommended: a spectrum analyzer or RF power meter for independent residual-carrier checks.
- No antenna. No over-the-air path. No unattenuated TX-to-RX cable.

### Steps

1. **Power off the Pluto.** Inspect the complete RF path: Pluto TX SMA → external attenuator → Pluto RX SMA. Confirm there is no antenna or alternate RF path. Confirm the attenuator rating covers the maximum possible output at the proposed internal attenuation and waveform peak.
2. **Record the setup.** Write down serial, URI, firmware, libiio version, cable, attenuator value/identifier, power-switch location, proposed LO, sample rate, bandwidth, internal attenuation, external attenuation, waveform digest, peak, and duration.
3. **Close other owners.** Quit IIO Oscilloscope, `iio_info`, probes, and any second ChromaSDR session that could open the same URI. Confirm the process-wide lease is free.
4. **Run hardware-free gates.** Run the package tests and the fake-backend fault-injection suite. Confirm TX defaults to off and the scripting and RTL interfaces have no TX authority.
5. **Connect with power off.** Attach the cable and attenuator. Keep the Pluto powered off while inspecting connectors. Then power on and open only the reviewed validation build.
6. **Preflight without RF.** Confirm DDS `raw=0`, TX attenuation at the safe default, TX buffer direction, sample size/format, TX LO/rate/bandwidth/port, FDD mode, and context timeout. Start RX first and leave TX stopped. Any missing attribute or readback mismatch is a stop condition.
7. **Record an RX noise baseline.** With DDS off and no TX buffer running, capture spectrum/peak data at the intended RX settings. Save the baseline with the run log.
8. **Acquire validation consent.** The UI must show cable-only operation, the exact pad value, device identity, LO/rate/bandwidth, internal attenuation, waveform peak, and duration. Consent applies to one finite validation burst only.
9. **Send one low-level validation burst.** Use the restricted validation permit, `cyclic=false`, the conservative internal attenuation, and a short finite tone waveform. Keep the watchdog and external power switch active. Do not increase power automatically.
10. **Check the validation result.** Confirm the received tone is at the expected offset, rises above the predeclared SNR threshold, has no clipping, and lasts no longer than authorized. After completion, keep RX running and confirm the expected-bin power returns to the baseline range and no residual carrier remains.
11. **Check software TX-off evidence.** Confirm the kill log order, DDS `raw=0`, maximum attenuation readback, stream/block destruction, and context destruction. If any check fails, disarm, remove Pluto power, and do not retry until the failure is understood.
12. **Only then issue a normal permit.** Bind it to the validated configuration and exact waveform. Send one finite burst. Monitor RX and, if available, an external instrument. No second burst without new consent.
13. **Exercise failures one at a time.** With the pad installed and power switch ready, test Stop, watchdog expiry, producer stall, RX error, TX error, cancellation, normal app quit, SIGTERM, and USB disconnect. After each, verify software readback and RX residual carrier. For force kill or power loss, verify with external instrumentation after power is restored.
14. **Repeat start/stop cycles.** Confirm there is no stale permit, DDS state, buffered sample, or lease after each cycle. Any anomaly is NO-GO.
15. **Shut down.** Run the kill switch, disarm, confirm DDS off and maximum attenuation, destroy the context, power off the Pluto, and only then remove the attenuator.

### Initial acceptance criteria

Declare numerical thresholds before the run. A reasonable starting point is:

- Expected validation tone at least 10 dB above the recorded baseline in the expected bin.
- No RX clipping during the validation burst.
- Post-burst expected-bin power within 3 dB of the baseline and no new sustained carrier above baseline +6 dB.
- Burst duration no greater than the permitted duration plus the documented guard.
- Every stop/error path produces the exact kill order and a valid TX-off readback.
- An external instrument, if used, shows no sustained carrier after stop.

These are loopback acceptance checks, not calibrated RF safety limits. If no external instrument is available, say so in the report; RX loopback alone cannot prove RF-off.

## Checklist for the cabled loopback setup

Check the following before the first cabled, attenuated RF burst.

- [ ] Pointer-encoded error handling is fixed and tested.
- [ ] TX uses one legal libiio API model; no high/low-level mixing and no cyclic buffer.
- [ ] Hardware preflight verifies devices, channels, attributes, buffer direction, format, firmware, and readback.
- [ ] Consent and one-shot permits are bound to the physical setup, exact waveform, validation report, and monotonic expiry.
- [ ] Actual samples, sample count, peak, duration, and 12-bit-left-justified encoding are validated.
- [ ] The synchronous kill switch runs on every partial-setup, completion, error, cancellation, watchdog, disconnect, and termination path.
- [ ] Context I/O and cleanup have finite deadlines; stalled cleanup reports TX-off unverified.
- [ ] Process-wide device ownership and app termination hooks are implemented.
- [ ] Fake-backend fault-injection tests and existing duplex policy tests pass.
- [ ] The external attenuator, cable-only path, power switch, and no-antenna setup have been physically inspected.
- [ ] The operator has explicitly armed the recorded setup.
- [ ] [docs/HANDOFF.md](HANDOFF.md) and [docs/validation.md](validation.md) will record the implementation, tests, hardware identity, setup, and result.

## Verification and limits of the 2026-12-15 review

- The worktree was clean at `fa0958e` when review began.
- `swift run ChromaSDRTests` was attempted. Other agents changed the shared worktree during the review, and the build stopped in unrelated [OFDMAAllocationRecovery.swift](../Sources/ChromaSDRCore/DSP/OFDM/OFDMAAllocationRecovery.swift) compile errors before tests ran. No fresh test pass is claimed here.
- The baseline handoff's 126/126 result and 13 duplex tests are prior evidence, not a new hardware result.
- No Pluto, RTL-SDR, libiio TX call, DDS command, or RF equipment was operated.
- The review checked official API behavior against ADI's libiio documentation and source. It did not test the installed `iio.framework`, hardware TX, or RF output.

## References

- [libiio 1.x migration guide](https://analogdevicesinc.github.io/libiio/main/migration/)
- [libiio buffer API](https://analogdevicesinc.github.io/libiio/main/api/c/buffer/)
- [libiio context API](https://analogdevicesinc.github.io/libiio/main/api/c/context/)
- [libiio top-level error API](https://analogdevicesinc.github.io/libiio/main/api/c/top/)
- [Official libiio header](https://github.com/analogdevicesinc/libiio/blob/main/include/iio/iio.h)
- [Official libiio stream implementation](https://github.com/analogdevicesinc/libiio/blob/main/stream.c)
- [Official libiio buffer implementation](https://github.com/analogdevicesinc/libiio/blob/main/buffer.c)
- [Official AD9361 libiio streaming example](https://github.com/analogdevicesinc/libiio/blob/main/examples/ad9361-iiostream.c)
- [ADI AD9361 IIO driver documentation](https://wiki.analog.com/resources/tools-software/linux-drivers/iio-transceiver/ad9361?do=export_raw)
- [ADI ADALM-PLUTO transmit guide](https://wiki.analog.com/university/tools/pluto/users/transmit)
- [ADI ADALM-PLUTO product page](https://www.analog.com/en/resources/evaluation-hardware-and-software/evaluation-boards-kits/ADALM-PLUTO.html)
- [ADI Pluto integer-to-buffer mapping Q&A](https://ez.analog.com/adiacademy/university-program/f/q-a/570806/mapping-from-integers-to-buffer-values-for-pluto-in-tx-and-rx)
