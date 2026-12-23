#!/usr/bin/env bash
set -euo pipefail
set +x
umask 077
export LC_ALL=C

usage() {
  cat <<'USAGE'
Usage: scripts/notarize.sh --run

Optional Developer ID signing and notarization enhancement. Open-source
releases do not require this script or Apple credentials; use
scripts/release.sh --notarize to opt in.

Build dist/ChromaSDR.app first, then sign, notarize, and staple it. The
script writes dist/ChromaSDR.dmg and dist/ChromaSDR.zip. It does not upload
or publish a release.

Required environment:
  DEVELOPER_ID_APPLICATION   Exact "Developer ID Application: Name (TEAMID)"
                             identity installed in the login keychain.
  APPLE_TEAM_ID              Ten-character Apple Developer team ID.

Choose exactly one notarization authentication mode:

  Apple ID:
    APPLE_ID                  Apple ID email address.
    APPLE_APP_SPECIFIC_PASSWORD
                              App-specific password, not the account password.

  App Store Connect API key:
    APPLE_API_KEY             PEM contents of the .p8 private key.
    APPLE_API_KEY_ID          API key ID.
    APPLE_API_ISSUER          API issuer ID.

The identity's team ID must match APPLE_TEAM_ID. Secrets are never printed.
USAGE
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

require_env() {
  local name
  for name in "$@"; do
    [[ -n "${!name:-}" ]] || die "$name is required"
  done
}

if [[ $# -eq 1 && "$1" == "--help" ]]; then
  usage
  exit 0
fi
if [[ $# -ne 1 || "$1" != "--run" ]]; then
  usage >&2
  exit 2
fi

require_env DEVELOPER_ID_APPLICATION APPLE_TEAM_ID
[[ "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || die "APPLE_TEAM_ID must be a ten-character Apple team ID"
[[ "$DEVELOPER_ID_APPLICATION" == "Developer ID Application:"* ]] || die "DEVELOPER_ID_APPLICATION must be a Developer ID Application identity"
if [[ "$DEVELOPER_ID_APPLICATION" =~ \(([A-Z0-9]{10})\)$ ]]; then
  IDENTITY_TEAM_ID="${BASH_REMATCH[1]}"
else
  die "DEVELOPER_ID_APPLICATION must end with the signing team ID in parentheses"
fi
[[ "$IDENTITY_TEAM_ID" == "$APPLE_TEAM_ID" ]] || die "signing identity team ID does not match APPLE_TEAM_ID"

apple_id_auth=0
api_key_auth=0
if [[ -n "${APPLE_ID:-}" || -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]]; then
  apple_id_auth=1
fi
if [[ -n "${APPLE_API_KEY:-}" || -n "${APPLE_API_KEY_ID:-}" || -n "${APPLE_API_ISSUER:-}" ]]; then
  api_key_auth=1
fi
if (( apple_id_auth + api_key_auth != 1 )); then
  die "set exactly one complete Apple ID or API-key authentication mode"
fi

if (( apple_id_auth )); then
  require_env APPLE_ID APPLE_APP_SPECIFIC_PASSWORD
  AUTH_MODE="apple-id"
else
  require_env APPLE_API_KEY APPLE_API_KEY_ID APPLE_API_ISSUER
  AUTH_MODE="api-key"
fi

for tool in codesign security ditto hdiutil spctl xcrun plutil awk; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool is unavailable: $tool"
done
xcrun --find notarytool >/dev/null 2>&1 || die "notarytool is unavailable; install Xcode or Apple command line tools that include it"
xcrun --find stapler >/dev/null 2>&1 || die "stapler is unavailable; install Xcode or Apple command line tools that include it"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/dist/ChromaSDR.app"
DMG="$ROOT/dist/ChromaSDR.dmg"
ZIP="$ROOT/dist/ChromaSDR.zip"
[[ -d "$APP" ]] || die "missing dist/ChromaSDR.app; run scripts/build-app.sh first"
[[ -f "$APP/Contents/Info.plist" ]] || die "app bundle is missing Contents/Info.plist"
[[ -x "$APP/Contents/MacOS/ChromaSDR" ]] || die "app bundle is missing its executable"
plutil -lint "$APP/Contents/Info.plist" >/dev/null || die "app Info.plist is invalid"

if ! identities="$(security find-identity -v -p codesigning)"; then
  die "could not read code-signing identities from the keychain"
fi
identity_count="$(printf '%s\n' "$identities" | awk -F '"' -v expected="$DEVELOPER_ID_APPLICATION" '$2 == expected { count++ } END { print count + 0 }')"
[[ "$identity_count" == "1" ]] || die "configured Developer ID Application identity was not found exactly once in the keychain"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/chromasdr-release.XXXXXX")"
cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" && "$WORK_DIR" == "${TMPDIR:-/tmp}/chromasdr-release."* ]]; then
    rm -rf -- "$WORK_DIR"
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

NOTARY_AUTH=()
if [[ "$AUTH_MODE" == "apple-id" ]]; then
  NOTARY_AUTH=(--apple-id "$APPLE_ID" --password "$APPLE_APP_SPECIFIC_PASSWORD" --team-id "$APPLE_TEAM_ID")
else
  API_KEY_PATH="$WORK_DIR/AuthKey.p8"
  printf '%s\n' "$APPLE_API_KEY" > "$API_KEY_PATH"
  chmod 600 "$API_KEY_PATH"
  NOTARY_AUTH=(--key "$API_KEY_PATH" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER")
fi

submit_notarization() {
  local artifact="$1"
  printf 'Submitting %s; waiting for Apple notarization...\n' "$(basename "$artifact")"
  xcrun notarytool submit "$artifact" --wait "${NOTARY_AUTH[@]}"
}

rm -f -- "$DMG" "$ZIP"

printf 'Signing the app with hardened runtime and a trusted timestamp...\n'
for module in "$APP"/Contents/PlugIns/*.bundle; do
  codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID_APPLICATION" "$module"
done
codesign --force --timestamp --options runtime --sign "$DEVELOPER_ID_APPLICATION" "$APP"
codesign --verify --strict --verbose=2 "$APP"

SUBMISSION_ZIP="$WORK_DIR/ChromaSDR-submission.zip"
ditto -c -k --keepParent "$APP" "$SUBMISSION_ZIP"
submit_notarization "$SUBMISSION_ZIP"

printf 'Stapling and verifying the app notarization ticket...\n'
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
codesign --verify --strict --verbose=2 "$APP"
spctl --assess --type execute --verbose=2 "$APP"

printf 'Creating the final ZIP with the stapled app...\n'
ditto -c -k --keepParent "$APP" "$ZIP"

DMG_STAGE="$WORK_DIR/dmg"
mkdir "$DMG_STAGE"
ditto "$APP" "$DMG_STAGE/ChromaSDR.app"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create -volname ChromaSDR -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG"
submit_notarization "$DMG"

printf 'Stapling and verifying the DMG notarization ticket...\n'
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"

ZIP_CHECK="$WORK_DIR/zip-check"
mkdir "$ZIP_CHECK"
ditto -x -k "$ZIP" "$ZIP_CHECK"
[[ -d "$ZIP_CHECK/ChromaSDR.app" ]] || die "final ZIP does not contain ChromaSDR.app"
codesign --verify --strict --verbose=2 "$ZIP_CHECK/ChromaSDR.app"
xcrun stapler validate "$ZIP_CHECK/ChromaSDR.app"
spctl --assess --type execute --verbose=2 "$ZIP_CHECK/ChromaSDR.app"

printf 'Notarization complete.\nApp: %s\nDMG: %s\nZIP: %s\n' "$APP" "$DMG" "$ZIP"
