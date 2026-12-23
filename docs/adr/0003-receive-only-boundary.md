# ADR-0003 · Receiver and Transmitter panes

## Status

Accepted.

## Decision

Each pane offers Receiver and Transmitter. Receiver is the default. The workspace can pair an independent receiver with a transmitter. Reserve one device per pane and explain how to resolve ownership conflicts. A Pluto transmitter can use the same device’s internal RX monitor for diagnostics.

The operator chooses the physical connection, source and delivery mode. Starting a stream keeps one device session open until Stop or the end of the input. Burst mode sends a finite waveform. The backend checks device identity, configuration, levels and sample bounds. A progress watchdog covers streaming and a deadline covers individual bursts. Stop, cancellation, failure, disconnect and quit all trigger TX-off. A Python run can schedule timed transmissions and pauses on the selected transmitter. It uses the same device and shutdown logic. Keep the [RTL oscillator experiment](../hardware-setup.md#check-the-rtl-tuner-oscillator) on the local receiver. It keys a tuner in discrete steps with uncontrolled power. A separate receiver [verified the frequency changes](../validation.md#rtl-oscillator-tracking) at the fourth harmonic. Reserve the Transmitter pane for hardware with an I/Q output path.

## Verification

Exercise the controls with a supported device. Report on-device measurements separately from independent reception and verify TX-off after a burst, continuous Stop and early cancellation.
