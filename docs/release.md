# ChromaSDR Release Automation

ChromaSDR ships under the [GNU General Public License, version 3](../LICENSE). A standard release uses ad hoc signing. [Developer ID signing and notarization](#optional-developer-id-and-notarization) are optional.

## Open-source release path

[scripts/release.sh](../scripts/release.sh) builds the app, prepares a guided macOS disk image and corresponding-source tarball, writes SHA-256 checksums, and includes the GPLv3 license and Gatekeeper notes. The default command writes local files. Publishing requires an existing tag and an explicit publish option.

Prepare the following tools before running the script.

- macOS 14 or newer with Swift 6.4 Command Line Tools or Xcode 27.
- `git`, `swift`, `plutil`, `lipo` and `shasum`.
- The macOS tools `codesign`, `ditto`, `hdiutil`, `SetFile` and `tiffutil`.
- Python 3.11 or later with pip. The [installer builder](../scripts/dmg/build.py) installs [three hash-pinned packages](../scripts/dmg/requirements.txt) into a temporary directory. CI uses Python 3.13. The packaged app has no dependency on these tools.
- `gh` authenticated to the target repository for `--publish` or `--publish-prepared`.

Run the checks from the repository root.

```bash
swift run ChromaSDRTests
swift run -c release ChromaSDRTests
scripts/release.sh --version 0.1.0 --dry-run
```

The dry run prints the resolved version, tag, output directory, and optional steps without building or publishing.

Before signing, the build strips debug paths from the packaged executable and its plugins. Packaging fails if the checkout path is still present. The local Swift build products retain their debugging information.

### Light and dark app icons

The [icon source](../assets/ChromaSDR.icon/icon.json) specifies both appearances.
Both use the same waveform layer from the light artwork. Only the background changes.
When Icon Composer tools are available, the build script compiles the source
into the app’s asset catalog. macOS 26 and later can pick the matching icon
for Finder and the Dock. The script checks the selected toolchain first and
then the standard Xcode installation if Command Line Tools are selected.
Set `DEVELOPER_DIR` to select another Xcode for this build.

Both [light](../assets/ChromaSDR-Light.icns) and [dark](../assets/ChromaSDR-Dark.icns)
icon sets ship in every bundle. Older systems and builds without an asset
catalog use the light Finder icon. The running app switches its Dock icon
when macOS changes appearance. The window theme preference is independent.

### Preparing a tagged release

Set [VERSION](../VERSION) to `X.Y.Z` or `X.Y.Z-beta`. Add the release highlights in `docs/releases/<version>.md`, using [the first beta](releases/0.1.0-beta.md) as an example. The workflow appends download and signing details and includes the same notes in the DMG. The build keeps the numeric part in `CFBundleShortVersionString` and the full version in `ChromaSDRReleaseVersion`. Wait for **Verify ChromaSDR** to pass on the commit. The release script checks the clean working tree, tag, commit, version file and packaged app version.

For example, to prepare 0.1.0 locally and start the hosted build after it succeeds, run the following commands.

```bash
git status --short --branch
git tag v0.1.0
scripts/release.sh --version 0.1.0 && git push origin refs/tags/v0.1.0
```

The script refuses to run if the working tree is dirty, the tag is missing or points elsewhere, `LICENSE` is not committed, the app version differs, or the output directory already exists.

For version 0.1.0, the output directory is `dist/release/v0.1.0/`.

- `ChromaSDR-0.1.0-macos.dmg` — the app, an Applications shortcut and a Finder background with installation instructions. The disk image also includes hidden copies of `LICENSE` and `RELEASE-NOTES.txt` (⌘⇧. in Finder).
- `ChromaSDR-0.1.0-source.tar.gz` — `git archive` of the exact tagged commit, including source and license.
- `SHA256SUMS` — checksums for the DMG and source archive.
- `ChromaSDR-0.1.0-release-notes.md` — release body with signing and Gatekeeper information.

To verify the downloaded artifacts, run the checksum command in their directory.

```bash
cd dist/release/v0.1.0
shasum -a 256 -c SHA256SUMS
```

### Publishing to GitHub

Use `--publish-prepared` to publish the files you just tested locally. With an existing remote tag and a fresh output directory, `--publish` can build and publish in one step.

```bash
scripts/release.sh --version 0.1.0 --publish
```

`--publish` requires an authenticated `gh` CLI and an existing remote tag that points exactly at `HEAD`. It refuses an existing release, creates a draft, uploads the DMG, source tarball, and `SHA256SUMS`, verifies every asset name and size, and only then publishes the draft. A failed upload or verification deletes the draft without deleting the tag. Because each invocation creates a fresh output directory, remove or move an earlier `dist/release/vX.Y.Z` directory before rerunning.

### Publish with GitHub Actions

For a beta, push the matching `vX.Y.Z-beta` tag and run **Release ChromaSDR** against it. Beta tags use manual dispatch for both preparation and publication. Leave **publish** off for a rehearsal. For example, `gh workflow run release.yml --ref v0.1.0-beta -f publish=true` tests and publishes the first beta as a GitHub prerelease.

Stable releases also start a preparation run when you push the tag.

1. Push a tag matching [VERSION](../VERSION), such as `v0.1.0`. The [release workflow](../.github/workflows/release.yml) checks the tag before running the [debug, simulator and release tests](testing.md#reproduce-the-ci-checks).
2. Download the artifact from the completed run to review the DMG, source archive, release notes and checksums. The files stay available for 14 days. The release script verifies and mounts the DMG read-only, checks the guide, icon positions, Applications link, license, notes and app metadata, then copies the app to a temporary Applications folder. After ejecting the disk it verifies the signature and loads all seven packs from the copy. It also checks the commit recorded in the source archive. The release notes identify the Mac architecture and signing method.
3. When ready to publish, select **Actions → Release ChromaSDR → Run workflow**, choose the tag and enable **publish**. The equivalent command for 0.1.0 is `gh workflow run release.yml --ref v0.1.0 -f publish=true`.

A manual run prepares and tests a fresh artifact set. Its publishing job downloads that same set by artifact ID, verifies its digest and calls `scripts/release.sh --version X.Y.Z --publish-prepared`. This checks both file hashes against `SHA256SUMS` and compares the source commit with the checked-out tag. Only the publishing job receives write access. A tag push alone leaves publication pending a manual run.

The upstream repository restricts its `release` environment to tags matching `v*.*.*`. The workflow checks the tag format and skips branches and forks. No Apple signing credentials are required for this path.

## Signing and Gatekeeper

The default release uses ad hoc signing. The builder checks the copied app with `codesign --verify --deep --strict`. Ad hoc signing checks bundle integrity. It provides neither publisher identity nor notarization.

Open the DMG and drag **ChromaSDR** onto **Applications**. Eject the image, then launch the copy in Applications. If Gatekeeper blocks the app, verify the checksum and source before choosing **System Settings → Privacy & Security → Open Anyway**. You can also build the app from source.

## Optional Developer ID and notarization

Run this command on the same clean tagged commit.

```bash
scripts/release.sh --version 0.1.0 --notarize
```

The script calls [scripts/notarize.sh](../scripts/notarize.sh), which reads signing credentials from the environment.

| Variable | Purpose |
|---|---|
| `DEVELOPER_ID_APPLICATION` | Exact `Developer ID Application: Name (TEAMID)` identity in the keychain. |
| `APPLE_TEAM_ID` | Ten-character Apple Developer team ID matching the identity. |
| `APPLE_ID` and `APPLE_APP_SPECIFIC_PASSWORD` | Apple ID authentication mode. |
| `APPLE_API_KEY`, `APPLE_API_KEY_ID`, and `APPLE_API_ISSUER` | App Store Connect API-key mode instead of Apple ID variables. |

Choose one authentication mode. The notarizer signs the app with the hardened runtime, obtains its ticket through a temporary disk image and staples it to the app. It builds the guided DMG from that app, signs the image and submits it to Apple. After stapling and Gatekeeper checks, `scripts/release.sh` copies the finished `dist/ChromaSDR.dmg` into the versioned release directory and validates the ticket again.

## Validation

These checks run locally without creating tags or releases.

```bash
for script in scripts/*.sh Examples/PeakMeter/build.sh; do
    bash -n "$script" || exit 1
done
scripts/release.sh --help
scripts/notarize.sh --help
scripts/release.sh --version 0.1.0 --dry-run
```

A real release also requires the package tests, a clean tagged commit, artifact checksum verification, and a clean-machine install check.

## Remaining release work

- For each release, verify the published DMG, corresponding source and checksums. Double-click the DMG in Finder and confirm that both icons and the instructions fit the window.
- Confirm a clean-machine Gatekeeper/install path for the chosen signing mode.
- Review third-party dependency and source licensing before each release.
- For a notarized build, verify the stapled ticket and Gatekeeper result on the downloaded archive.
