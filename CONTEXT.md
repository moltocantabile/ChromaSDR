# ChromaSDR concepts

ChromaSDR is a native macOS software-defined radio app. A workspace can
show several radios at once. Each pane starts in Receiver mode. Switching
to Transmitter changes the controls and leaves the output idle until Send.

## Radio ownership

A **receiver session** owns a configured stream and its UI state. Two VFOs
can demodulate different signals from the same input. A second physical
radio has its own session. A paired receiver and transmitter share one
duplex device, with independent tuning and gain on each path. A device
name alone cannot tell you which operations or frequency ranges it supports.

Native drivers and SoapySDR load at runtime. Remote sources include rtl_tcp
and SpyServer. Use the [multi-device guide](docs/multi-device-design.md)
when changing device selection, linked tuning or speaker routing.

## Samples and measurements

- `IQBuffer` stores normalized `Float` pairs in I, Q order. Nominal component
  values range from −1 to +1. Count complex samples separately from floats.
- Store frequency as a `Double` in Hz. Include units such as `Hz`, `seconds`,
  `dB` and `dBFS` in identifiers. A spectrum slice gives power in dBFS over
  a frequency span with a resolution bandwidth.
- An activity trace records a timestamped spectrum for one device. Activity
  Atlas compares saved traces. Adaptive scanning spends more time on newly
  active or changing spectrum.
- Sample indices describe the buffers that the driver delivered. Compare
  them with elapsed time and available hardware timestamps when diagnosing
  gaps or clock drift.

## Feature packs and scripts

The packaged app loads feature packs at launch. SwiftPM development runs
use a static registry, so verify pack discovery in the packaged app. The
[architecture guide](docs/architecture.md) describes the host, bundled
packs and separately installed tools.

The Python console starts a worker process for each run. A script submits
structured commands for the app to validate and execute. Stop terminates
the worker and cancels the active radio sequence. See [scripting](docs/scripting.md)
for the command format and examples.
