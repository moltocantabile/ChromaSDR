#!/usr/bin/env bash
set -euo pipefail
set +x
umask 022
export LC_ALL=C

usage() {
  cat <<'USAGE'
Usage: scripts/release.sh --version X.Y.Z [--notarize] [--publish | --publish-prepared] [--dry-run]

Prepare a GPLv3 release from a clean, exactly tagged commit. The default
builds artifacts only; it never creates a tag or publishes a release.

Options:
  --version X.Y.Z  Stable or beta version (X.Y.Z-beta). The matching tag must point at HEAD.
  --notarize       Optionally run scripts/notarize.sh with Developer ID
                   credentials. Not required for open-source releases.
  --publish        Create a draft release, upload and verify every asset,
                   then publish it. Requires gh authentication and a
                   remote tag at HEAD.
  --publish-prepared
                   Verify and publish an existing artifact set for this
                   exact tag, preserving the original build and signatures.
  --dry-run        Print the resolved plan and exit without building.
  --help           Show this help.

Outputs:
  dist/release/vX.Y.Z/ChromaSDR-X.Y.Z-macos.zip
  dist/release/vX.Y.Z/ChromaSDR-X.Y.Z-source.tar.gz
  dist/release/vX.Y.Z/SHA256SUMS
  dist/release/vX.Y.Z/ChromaSDR-X.Y.Z-release-notes.md
USAGE
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

VERSION=""
NOTARIZE=0
PUBLISH=0
PREPARED=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || die "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --notarize)
      NOTARIZE=1
      shift
      ;;
    --publish|--publish-prepared)
      (( PUBLISH == 0 )) || die "choose a single publish mode"
      PUBLISH=1
      if [[ "$1" == "--publish-prepared" ]]; then PREPARED=1; fi
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "unknown argument: $1"
      ;;
  esac
done

(( ! PREPARED || ! NOTARIZE )) || die "--notarize requires a new build"
[[ -n "$VERSION" ]] || die "--version is required"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-beta)?$ ]] || die "version must have the form X.Y.Z or X.Y.Z-beta"
PRERELEASE=false
if [[ "$VERSION" == *-beta ]]; then PRERELEASE=true; fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
TAG="v$VERSION"
OUTPUT_DIR="$ROOT/dist/release/$TAG"

if (( DRY_RUN )); then
  cat <<PLAN
Release plan (dry run; nothing will be built or published)
  Version: $VERSION
  Tag: $TAG
  Prerelease: $PRERELEASE
  Output: $OUTPUT_DIR
  Use prepared archives: $([[ $PREPARED -eq 1 ]] && printf yes || printf no)
  Notarization: $([[ $NOTARIZE -eq 1 ]] && printf enabled || printf disabled)
  Publish: $([[ $PUBLISH -eq 1 ]] && printf enabled || printf disabled)
PLAN
  exit 0
fi

for tool in git swift plutil shasum; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool is unavailable: $tool"
done
if (( NOTARIZE )) && ! command -v codesign >/dev/null 2>&1; then
  die "--notarize requires codesign"
fi
[[ "$(cat "$ROOT/VERSION")" == "$VERSION" ]] || die "requested version must match VERSION"
[[ -f "$ROOT/LICENSE" ]] || die "missing LICENSE"
git ls-files --error-unmatch LICENSE >/dev/null 2>&1 || die "LICENSE must be committed before releasing"
[[ -z "$(git status --porcelain)" ]] || die "working tree must be clean before releasing"

HEAD_COMMIT="$(git rev-parse HEAD)"
TAG_COMMIT="$(git rev-parse -q --verify "refs/tags/${TAG}^{commit}" || true)"
[[ "$TAG_COMMIT" == "$HEAD_COMMIT" ]] || die "tag $TAG must point exactly at HEAD ($HEAD_COMMIT)"
if (( PREPARED )); then
  [[ -d "$OUTPUT_DIR" && ! -L "$OUTPUT_DIR" ]] || die "missing release directory: $OUTPUT_DIR"
else
  [[ ! -e "$OUTPUT_DIR" ]] || die "output already exists: $OUTPUT_DIR"
fi

if (( PUBLISH )); then
  command -v gh >/dev/null 2>&1 || die "gh is required for --publish"
  gh auth status >/dev/null 2>&1 || die "gh is not authenticated"
  remote_refs="$(git ls-remote origin "refs/tags/$TAG" "refs/tags/$TAG^{}")" || die "could not read remote tag $TAG"
  remote_commit=""
  while read -r hash ref; do
    if [[ "$ref" == "refs/tags/$TAG^{}" ]]; then
      remote_commit="$hash"
    fi
  done <<< "$remote_refs"
  if [[ -z "$remote_commit" ]]; then
    while read -r hash ref; do
      if [[ "$ref" == "refs/tags/$TAG" ]]; then
        remote_commit="$hash"
      fi
    done <<< "$remote_refs"
  fi
  [[ "$remote_commit" == "$HEAD_COMMIT" ]] || die "remote tag $TAG must point exactly at HEAD ($HEAD_COMMIT)"
  if gh release view "$TAG" >/dev/null 2>&1; then
    die "GitHub release $TAG already exists"
  fi
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/chromasdr-release.XXXXXX")"
DRAFT_CREATED=0
cleanup() {
  local status=$?
  trap - EXIT
  if [[ "$DRAFT_CREATED" == "1" ]]; then
    local draft_state
    draft_state="$(gh release view "$TAG" --json isDraft --jq '.isDraft' 2>/dev/null || true)"
    if [[ "$draft_state" == "true" ]]; then
      gh release delete "$TAG" --yes >/dev/null 2>&1 || printf 'warning: could not delete draft release %s\n' "$TAG" >&2
    fi
  fi
  if [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" && "$WORK_DIR" == "${TMPDIR:-/tmp}/chromasdr-release."* ]]; then
    rm -rf -- "$WORK_DIR"
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if (( ! PREPARED )); then
  APP="$ROOT/dist/ChromaSDR.app"
  scripts/build-app.sh

  [[ -f "$APP/Contents/Info.plist" ]] || die "app bundle is missing Contents/Info.plist"
  [[ -x "$APP/Contents/MacOS/ChromaSDR" ]] || die "app bundle is missing its executable"
  plutil -lint "$APP/Contents/Info.plist" >/dev/null || die "app Info.plist is invalid"
  APP_VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$APP/Contents/Info.plist")"
  [[ "$APP_VERSION" == "${VERSION%-beta}" ]] || die "app version $APP_VERSION does not match requested version $VERSION"
  [[ "$(plutil -extract ChromaSDRReleaseVersion raw -o - "$APP/Contents/Info.plist")" == "$VERSION" ]] || die "packaged release channel differs from VERSION"

  if (( NOTARIZE )); then
    scripts/notarize.sh --run
    codesign --verify --deep --strict --verbose=2 "$APP"
    xcrun stapler validate "$APP"
    spctl --assess --type execute --verbose=2 "$APP"
    SIGNING_NOTE="Developer ID signed and notarized"
  elif command -v codesign >/dev/null 2>&1; then
    codesign --force --sign - "$APP"
    codesign --verify --deep --strict --verbose=2 "$APP"
    SIGNING_NOTE="ad-hoc signed"
  else
    SIGNING_NOTE="unsigned; codesign is unavailable"
  fi

  ARCHS="$(lipo -archs "$APP/Contents/MacOS/ChromaSDR")"
  STAGE="$WORK_DIR/ChromaSDR-$VERSION-macos"
  mkdir -p "$STAGE"
  if command -v ditto >/dev/null 2>&1; then
    ditto "$APP" "$STAGE/ChromaSDR.app"
  else
    cp -R "$APP" "$STAGE/ChromaSDR.app"
  fi
  cp "$ROOT/LICENSE" "$STAGE/LICENSE"

  GATEKEEPER_NOTE=""
  if [[ "$SIGNING_NOTE" != "Developer ID signed and notarized" ]]; then
    GATEKEEPER_NOTE="This archive is not notarized. Gatekeeper may warn or block it. If you trust this release, use System Settings > Privacy & Security > Open Anyway, or build from source."
  fi

  RELEASE_NOTES="$WORK_DIR/ChromaSDR-$VERSION-release-notes.md"
  HIGHLIGHTS="$ROOT/docs/releases/$VERSION.md"
  if [[ -s "$HIGHLIGHTS" ]]; then
    cat "$HIGHLIGHTS" > "$RELEASE_NOTES"
  else
    printf 'ChromaSDR %s runs on macOS 14 or later.\n' "$VERSION" > "$RELEASE_NOTES"
  fi
  cat >> "$RELEASE_NOTES" <<NOTES

## Downloads and verification

- \`ChromaSDR-$VERSION-macos.zip\` contains the $ARCHS app and its seven feature packs.
- \`ChromaSDR-$VERSION-source.tar.gz\` contains the corresponding GPLv3 source. Run \`scripts/build-app.sh\` from the extracted directory to build it.
- Save both archives and \`SHA256SUMS\` in the same directory and run \`shasum -a 256 -c SHA256SUMS\`.

This build is $SIGNING_NOTE. $GATEKEEPER_NOTE
NOTES
  cp "$RELEASE_NOTES" "$STAGE/RELEASE-NOTES.txt"

  APP_ZIP="$WORK_DIR/ChromaSDR-$VERSION-macos.zip"
  if command -v ditto >/dev/null 2>&1; then
    ditto -c -k --keepParent "$STAGE" "$APP_ZIP"
  else
    command -v zip >/dev/null 2>&1 || die "zip is required when ditto is unavailable"
    (cd "$WORK_DIR" && zip -q -r "$APP_ZIP" "ChromaSDR-$VERSION-macos")
  fi

  # Test the exact files a user will extract, including plugin loader paths.
  EXTRACTED="$WORK_DIR/extracted"
  mkdir -p "$EXTRACTED"
  if command -v ditto >/dev/null 2>&1; then
    ditto -x -k "$APP_ZIP" "$EXTRACTED"
  else
    unzip -q "$APP_ZIP" -d "$EXTRACTED"
  fi
  ARCHIVE_DIR="$EXTRACTED/ChromaSDR-$VERSION-macos"
  ARCHIVED_APP="$ARCHIVE_DIR/ChromaSDR.app"
  cmp "$ROOT/LICENSE" "$ARCHIVE_DIR/LICENSE"
  cmp "$APP/Contents/Info.plist" "$ARCHIVED_APP/Contents/Info.plist"
  if command -v codesign >/dev/null 2>&1; then
    codesign --verify --deep --strict "$ARCHIVED_APP"
  fi
  "$ARCHIVED_APP/Contents/MacOS/ChromaSDR" --check-packs

  SOURCE_TARBALL="$WORK_DIR/ChromaSDR-$VERSION-source.tar.gz"
  git archive --format=tar.gz --prefix="ChromaSDR-$VERSION-source/" HEAD > "$SOURCE_TARBALL"
  gzip -dc "$SOURCE_TARBALL" > "$WORK_DIR/source.tar"
  [[ "$(git get-tar-commit-id < "$WORK_DIR/source.tar")" == "$HEAD_COMMIT" ]] || die "source archive commit mismatch"

  (
    cd "$WORK_DIR"
    shasum -a 256 "$(basename "$APP_ZIP")" "$(basename "$SOURCE_TARBALL")" > SHA256SUMS
  )
  (
    cd "$WORK_DIR"
    shasum -a 256 -c SHA256SUMS
  )

  mkdir -p "$(dirname "$OUTPUT_DIR")"
  mkdir "$OUTPUT_DIR"
  mv "$WORK_DIR/ChromaSDR-$VERSION-macos.zip" \
     "$WORK_DIR/ChromaSDR-$VERSION-source.tar.gz" \
     "$WORK_DIR/SHA256SUMS" \
     "$RELEASE_NOTES" \
     "$OUTPUT_DIR/"

  printf 'Prepared release artifacts in %s\n' "$OUTPUT_DIR"
fi

if (( PUBLISH )); then
  ASSETS=(
    "$OUTPUT_DIR/ChromaSDR-$VERSION-macos.zip"
    "$OUTPUT_DIR/ChromaSDR-$VERSION-source.tar.gz"
    "$OUTPUT_DIR/SHA256SUMS"
  )

  NOTES="$OUTPUT_DIR/ChromaSDR-$VERSION-release-notes.md"
  for file in "${ASSETS[@]}" "$NOTES"; do
    [[ -s "$file" && ! -L "$file" ]] || die "missing or invalid release file: $file"
  done
  # Compare against the two expected filenames without reading paths from
  # a downloaded manifest. The source archive must identify the tagged tree.
  (
    cd "$OUTPUT_DIR"
    shasum -a 256 "ChromaSDR-$VERSION-macos.zip" "ChromaSDR-$VERSION-source.tar.gz" | cmp - SHA256SUMS
  ) || die "release checksums differ from the prepared archives"
  gzip -dc "${ASSETS[1]}" > "$WORK_DIR/source.tar"
  [[ "$(git get-tar-commit-id < "$WORK_DIR/source.tar")" == "$HEAD_COMMIT" ]] || die "source archive belongs to another commit"

  verify_release_assets() {
    local remote_assets asset name size found remote_name remote_size
    remote_assets="$(gh release view "$TAG" --json assets --jq '.assets[] | [.name, .size] | @tsv')"
    for asset in "${ASSETS[@]}"; do
      name="$(basename "$asset")"
      size="$(wc -c < "$asset" | tr -d '[:space:]')"
      found=0
      while IFS=$'\t' read -r remote_name remote_size; do
        if [[ "$remote_name" == "$name" && "$remote_size" == "$size" ]]; then
          found=1
        fi
      done <<< "$remote_assets"
      [[ "$found" == "1" ]] || die "release asset verification failed: $name"
    done
  }

  gh release create "$TAG" \
    --verify-tag \
    --draft --prerelease="$PRERELEASE" \
    --title "ChromaSDR $VERSION" \
    --notes-file "$NOTES"
  DRAFT_CREATED=1

  [[ "$(gh release view "$TAG" --json isDraft --jq '.isDraft')" == "true" ]] || die "release was not created as a draft"
  [[ "$(gh release view "$TAG" --json isPrerelease --jq '.isPrerelease')" == "$PRERELEASE" ]] || die "draft release channel does not match the tag"
  gh release upload "$TAG" "${ASSETS[@]}"
  verify_release_assets
  [[ "$(gh release view "$TAG" --json isDraft --jq '.isDraft')" == "true" ]] || die "release is not a draft before publishing"

  gh release edit "$TAG" --draft=false --prerelease="$PRERELEASE"
  DRAFT_CREATED=0
  verify_release_assets
  [[ "$(gh release view "$TAG" --json isDraft --jq '.isDraft')" == "false" ]] || die "release was not published"
  [[ "$(gh release view "$TAG" --json isPrerelease --jq '.isPrerelease')" == "$PRERELEASE" ]] || die "published release channel does not match the tag"
  printf 'Published GitHub release %s\n' "$TAG"
fi
