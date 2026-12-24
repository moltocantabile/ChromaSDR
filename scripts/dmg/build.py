"""Build and exercise the Finder installer without a desktop or Automation access."""

import argparse
import filecmp
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
LICENSE = HERE.parents[1] / "LICENSE"
ICONS = {"ChromaSDR.app": (160, 200), "Applications": (500, 200)}


def run(*args):
    subprocess.run(args, check=True)


def check_image(image, app, notes, work):
    from ds_store import DSStore

    run("hdiutil", "verify", "-quiet", image)
    mount = work / "mounted"
    mount.mkdir()
    run("hdiutil", "attach", "-quiet", "-readonly", "-nobrowse", "-noautoopen",
        "-mountpoint", mount, image)
    try:
        if os.readlink(mount / "Applications") != "/Applications":
            raise ValueError("Incorrect Applications link")
        for name, expected in [("LICENSE", LICENSE), ("RELEASE-NOTES.txt", notes),
                               ("ChromaSDR.app/Contents/Info.plist", app / "Contents/Info.plist")]:
            if not filecmp.cmp(mount / name, expected, shallow=False):
                raise ValueError(f"Installer content mismatch for {name}")
        with DSStore.open(str(mount / ".DS_Store"), "r") as layout:
            if not layout["."]["icvp"]["backgroundImageAlias"] or not (mount / ".background.tiff").is_file():
                raise ValueError("Missing installation guide")
            for name, point in ICONS.items():
                if tuple(layout[name]["Iloc"]) != point:
                    raise ValueError(f"Incorrect Finder position for {name}")
        # Exercise a user-style copy, never write to the real Applications directory.
        installed = work / "Applications" / app.name
        run("ditto", mount / app.name, installed)
    finally:
        run("hdiutil", "detach", "-quiet", mount)
    run("codesign", "--verify", "--deep", "--strict", installed)
    run(installed / "Contents/MacOS/ChromaSDR", "--check-packs")


def build(app, notes, output, work):
    # Only the packaging process needs the Finder layout tools.
    packages = work / "packages"
    run(sys.executable, "-m", "pip", "--disable-pip-version-check", "install", "--quiet",
        "--only-binary=:all:", "--require-hashes", "--target", packages, "-r", HERE / "requirements.txt")
    sys.path.insert(0, str(packages))
    import dmgbuild

    run("swift", HERE / "background.swift", work)
    image = work / "ChromaSDR.dmg"
    dmgbuild.build_dmg(str(image), "ChromaSDR", settings={
        "files": [str(app), str(LICENSE), (str(notes), "RELEASE-NOTES.txt")],
        "hide": ["LICENSE", "RELEASE-NOTES.txt"],
        "symlinks": {"Applications": "/Applications"},
        "icon": str(app / "Contents/Resources/ChromaSDR-Light.icns"),
        "background": str(work / "Guide.png"),
        "window_rect": ((180, 180), (660, 488)),
        "icon_locations": ICONS,
        "icon_size": 116,
        "text_size": 14,
    })
    check_image(image, app, notes, work)
    image.replace(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("notes", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.app.name != "ChromaSDR.app" or not args.app.is_dir() or not args.notes.is_file():
        parser.error("expected a ChromaSDR.app bundle and a release notes file")
    if args.output.suffix != ".dmg" or args.output.is_symlink():
        parser.error("expected a .dmg output file")
    # The notarization wrapper uses a private umask for credentials. Only the
    # public files created inside the image should use normal read permissions.
    os.umask(0o022)
    with tempfile.TemporaryDirectory(prefix="chromasdr-dmg.", dir=args.output.absolute().parent) as tmp:
        build(args.app.resolve(), args.notes.resolve(), args.output.absolute(), Path(tmp))
