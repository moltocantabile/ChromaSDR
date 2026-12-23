#!/bin/bash
set -euo pipefail

# Reproduce the RDS checks on University of Cambridge DSP exercises 13 and 14.
# RDSTapTests verifies the published fixture sizes and pinned SHA-256 digests.
if [[ $# -gt 1 || ( $# -eq 1 && $1 != --wideband ) ]]; then
    echo "Usage: $0 [--wideband]" >&2
    exit 2
fi

cd "$(dirname "$0")/.."
directory=$(mktemp -d "${TMPDIR:-/tmp}/chromasdr-rds.XXXXXXXX")
trap 'rm -rf "$directory"' EXIT
base=https://www.cl.cam.ac.uk/teaching/1213/DSP

download() {
    curl --fail --location --silent --show-error --proto '=https' \
        --max-time 180 --retry 2 --output "$directory/$1" "$base/$1"
}

if [[ -z ${CHROMASDR_RDS_CAMBRIDGE_IQ:-} ]]; then
    download iq-fm-96M-240k.dat
    export CHROMASDR_RDS_CAMBRIDGE_IQ="$directory/iq-fm-96M-240k.dat"
fi
if [[ $# -eq 1 ]]; then
    if [[ -z ${CHROMASDR_RDS_CAMBRIDGE_WIDEBAND_IQ:-} ]]; then
        download iq-fm-97M-3.6M.dat
        export CHROMASDR_RDS_CAMBRIDGE_WIDEBAND_IQ="$directory/iq-fm-97M-3.6M.dat"
    fi
else
    unset CHROMASDR_RDS_CAMBRIDGE_WIDEBAND_IQ
fi
CHROMASDR_TEST_FILTER="RDS Cambridge" scripts/replay-tests.sh
