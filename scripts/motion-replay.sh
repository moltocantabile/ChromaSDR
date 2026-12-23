#!/bin/bash
set -euo pipefail

# MoCap2Radar v3 by Chen, Parker and Arora. The tests check the three
# original radar CSVs against the authors' SHA256SUMS before parsing.
if [[ $# -ne 0 ]]; then
    echo "Usage: $0" >&2
    exit 2
fi
cd "$(dirname "$0")/.."
export CHROMASDR_TEST_FILTER='motion radar replay'
if [[ -n ${CHROMASDR_MOTION_RADAR_DIR:-} ]]; then
    exec scripts/replay-tests.sh
fi
directory=$(mktemp -d "${TMPDIR:-/tmp}/chromasdr-motion.XXXXXXXX")
trap 'rm -rf "$directory"' EXIT
base=https://huggingface.co/datasets/ACICULA/mocap2radar/resolve/9ff81180fab91238a0125d6e0befe749b52337a1
for name in DiagonalLong4 DiagonalLong4Fast RandomWalk2; do
    curl --fail --location --silent --show-error --proto '=https' \
        --max-time 120 --max-filesize 1300000 --retry 2 \
        --output "$directory/$name.csv" "$base/raw/v3/radar/$name.csv"
done

CHROMASDR_MOTION_RADAR_DIR="$directory" scripts/replay-tests.sh
