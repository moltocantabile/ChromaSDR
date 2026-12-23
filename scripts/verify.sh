#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

case "${1:-}" in
  --ci) ci=1 ;;
  "") ci=0 ;;
  *) echo "Usage: scripts/verify.sh [--ci]" >&2; exit 2 ;;
esac
if (( $# > 1 )); then echo "Usage: scripts/verify.sh [--ci]" >&2; exit 2; fi

if (( ci )); then
  unset CHROMASDR_TEST_FILTER CHROMASDR_UI_SMOKE CHROMASDR_SOAK_SECONDS
  unset CHROMASDR_CONTROL_HARDWARE CHROMASDR_PLUTO_STREAM_HARDWARE
  swift --version
  python3 --version
  for script in scripts/*.sh Examples/PeakMeter/build.sh; do bash -n "$script"; done
  python3 -m compileall -q scripts

  # A framework build may put the shared library at the framework root.
  library="$(python3 - <<'PY'
from pathlib import Path
import sys
import sysconfig

directory = sysconfig.get_config_var("LIBDIR")
name = sysconfig.get_config_var("LDLIBRARY")
paths = [Path(sys.base_prefix) / "Python"]
if directory and name:
    paths.insert(0, Path(directory) / name)
for path in paths:
    if path.is_file():
        print(path.resolve())
        break
else:
    sys.exit("Could not locate the CPython shared library")
PY
)"
  export CHROMASDR_LIBPYTHON="$library"
  Examples/PeakMeter/build.sh
  export CHROMASDR_TOOL_FIXTURE="$PWD/dist/PeakMeter.bundle"
fi

swift build
debug="$(swift build --show-bin-path)"
"$debug/ChromaSDRTests"

if (( ci )); then
  "$debug/ChromaSDRProbe" --device simulator --frequency 100000000 --rate 2048000
  "$debug/ChromaSDRStress" --device simulator --seconds 1 --sessions 2 --cycles 2
  # Workspace tests launch the control executable next to the test runner.
  swift build -c release
  release="$(swift build -c release --show-bin-path)"
  "$release/ChromaSDRTests"
fi

if [[ -n "$(git status --porcelain)" ]]; then
  printf '\nWorking tree has uncommitted changes.\n' >&2
fi

printf '\nChromaSDR verification complete.\n'
