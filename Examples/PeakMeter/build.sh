#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:-../../dist/PeakMeter.bundle}"
mkdir -p "$(dirname "$output")"
swiftc -swift-version 6 -O -parse-as-library PeakMeter.swift -Xlinker -bundle \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist -o "$output"
codesign --force --sign "${PLUGIN_IDENTITY:--}" "$output"
codesign --verify --strict "$output"
