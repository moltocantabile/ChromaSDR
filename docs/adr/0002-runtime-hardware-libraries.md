# ADR-0002: Runtime-Loaded Hardware Libraries

## Status

Accepted

## Context

RTL-SDR support normally links `librtlsdr`; Pluto support uses libiio. Users may have either device, both, or neither. Hard-linking would make the whole application dependent on optional native packages.

## Decision

Load `librtlsdr` and libiio dynamically in the hardware module. Report missing libraries and devices as typed errors. Keep recordings and remote receivers usable with neither library installed. Inject deterministic test devices from the separate `ChromaSDRFixtures` target.

## Consequences

- The app builds and runs without SDR dependencies installed.
- Hardware support can be validated independently.
- Dynamic bindings require careful lifetime, cancellation, and thread-safety handling.
