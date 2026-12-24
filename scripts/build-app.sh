#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="$(cat "$ROOT/VERSION")"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-beta)?$ ]]; then
  printf 'Expected X.Y.Z or X.Y.Z-beta in VERSION.\n' >&2
  exit 1
fi
APP="$ROOT/dist/ChromaSDR.app"
BIN_DIR="$(cd "$ROOT" && swift build -c release --show-bin-path)"
BINARY="$BIN_DIR/ChromaSDRHost"

(cd "$ROOT" && swift build -c release)

# Test devices must remain in the test and probe executables.
if nm "$BINARY" | grep -E 'ChromaSDRFixtures|SimulatedSDR|DuplexSimulator' >/dev/null; then
  printf 'The app links developer radio fixtures. Check the SwiftPM target dependencies.\n' >&2
  exit 1
fi

if [[ -e "$APP" ]]; then
  if [[ "$APP" != "$ROOT/dist/ChromaSDR.app" ]]; then
    printf 'Refusing to replace unexpected path: %s\n' "$APP" >&2
    exit 1
  fi
  rm -rf "$APP"
fi

# Remove local object paths from the distribution copies before signing.
# Keep the host's exported symbols for modules linked with -bundle_loader.
strip_debug_paths() {
  xcrun strip -S -no_code_signature_warning "$1"
  if LC_ALL=C grep -aFq -- "$ROOT/" "$1"; then
    printf 'Build directory remains in %s after stripping debug symbols.\n' "$(basename "$1")" >&2
    exit 1
  fi
}

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINARY" "$APP/Contents/MacOS/ChromaSDR"
strip_debug_paths "$APP/Contents/MacOS/ChromaSDR"
cp "$ROOT/assets/ChromaSDR-"{Light,Dark}.icns "$APP/Contents/Resources/"

# Bind each pack to this host. The linker checks its imports and the
# dynamic loader resolves them to the single copy of the app's Swift types.
PACKS="$APP/Contents/PlugIns"
mkdir -p "$PACKS"
for name in Channels Satellite Analysis Traffic Python Control RTLOscillator; do
  objects=("$BIN_DIR/${name}Pack.o")
  if [[ ! -f "${objects[0]}" ]]; then
    objects=("$BIN_DIR/${name}Pack.build/"*.swift.o)
  fi
  module="$PACKS/$name.bundle"
  swiftc -target "$(uname -m)-apple-macos14.0" -Xlinker -bundle \
    -Xlinker -bundle_loader -Xlinker "$BINARY" "${objects[@]}" -o "$module"
  strip_debug_paths "$module"
  if command -v codesign >/dev/null; then codesign --force --sign - "$module"; fi
done

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>ChromaSDR</string>
  <key>CFBundleIconFile</key>
  <string>ChromaSDR-Light.icns</string>
  <key>CFBundleIdentifier</key>
  <string>local.chromasdr.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>ChromaSDR</string>
  <key>CFBundleDisplayName</key>
  <string>ChromaSDR</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>ChromaSDR uses microphone audio as the signal source when you start a voice transmission.</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
PLIST
plutil -insert CFBundleShortVersionString -string "${VERSION%-beta}" "$APP/Contents/Info.plist"
plutil -insert ChromaSDRReleaseVersion -string "$VERSION" "$APP/Contents/Info.plist"

for ICON in "$(plutil -extract CFBundleIconFile raw "$APP/Contents/Info.plist")" ChromaSDR-Dark.icns; do
  if ! sips -g pixelWidth "$APP/Contents/Resources/$ICON" | grep 'pixelWidth: 1024$' >/dev/null; then
    printf '%s must include a 1024-pixel representation.\n' "$ICON" >&2
    exit 1
  fi
done

# Xcode 26+ can embed both appearances for Finder and the Dock. Keep
# the full ICNS files for older systems and Command Line Tools builds.
developer="${DEVELOPER_DIR:-$(xcode-select -p)}"
if [[ -z "${DEVELOPER_DIR:-}" && ! -x "$developer/usr/bin/actool" ]]; then
  developer="/Applications/Xcode.app/Contents/Developer"
fi
if DEVELOPER_DIR="$developer" xcrun --find ictool >/dev/null 2>&1; then
  catalog="$(mktemp -d)"
  trap 'rm -rf "$catalog"' EXIT
  DEVELOPER_DIR="$developer" xcrun actool "$ROOT/assets/ChromaSDR.icon" \
    --compile "$catalog" --app-icon ChromaSDR --platform macosx --target-device mac \
    --minimum-deployment-target 14.0 --output-partial-info-plist "$catalog/icons.plist" \
    --output-format human-readable-text
  cp "$catalog/Assets.car" "$APP/Contents/Resources/"
  plutil -insert CFBundleIconName -string ChromaSDR "$APP/Contents/Info.plist"
fi

# Seal the completed local bundle, including its Info.plist.
if command -v codesign >/dev/null; then
  codesign --force --sign - "$APP"
  codesign --verify --deep --strict "$APP"
fi

"$APP/Contents/MacOS/ChromaSDR" --check-packs
printf 'Built %s\n' "$APP"
