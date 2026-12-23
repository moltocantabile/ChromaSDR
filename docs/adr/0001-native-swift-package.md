# ADR-0001: Native Swift Package Application

## Status

Accepted

## Context

The target is a lightweight macOS application. The development machine has Apple Swift 6 Command Line Tools but not full Xcode. A cross-platform GUI stack would add runtime weight and weaken native integration.

## Decision

Use a Swift Package executable with SwiftUI, AppKit, MetalKit, AVFoundation, and Accelerate. Keep the DSP, hardware, and feature layers in separate modules.

## Consequences

- `swift build`, `swift run`, and the custom test runner work with Command Line Tools.
- Native controls, accessibility, window behavior, and system appearance come from the platform.
- An Xcode project can be generated later without changing the architecture.
