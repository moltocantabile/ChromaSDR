#!/bin/bash
set -euo pipefail

# SDRangel's public NO-84 satellite baseband example. No radio is involved.
if [[ $# -gt 1 || ( $# -eq 1 && "${1:0:1}" == - ) ]]; then
    echo "Usage: $0 [no84.zip]" >&2
    exit 2
fi
directory=$(mktemp -d "${TMPDIR:-/tmp}/chromasdr-no84.XXXXXXXX")
trap 'rm -rf "$directory"' EXIT
archive="$directory/no84.zip"
if [[ $# -eq 1 ]]; then
    /usr/bin/head -c 3299586 <"$1" >"$archive"
else
    curl --fail --silent --show-error --max-time 90 --max-filesize 3299585 \
        --output "$archive" https://www.sdrangel.org/iq/no84.zip
fi
if [[ $(/usr/bin/shasum -a 256 <"$archive") != "d949e98670e167f359bd1688f548c836f7ce4160dfc20d0ec4228c17de4cd89e  -" ]]; then
    echo "SDRangel NO-84 archive checksum mismatch." >&2
    exit 1
fi
/usr/bin/tar -xOf "$archive" no84.2021-12-15T22_38_34_739.wav >"$directory/no84.wav"
cd "$(dirname "$0")/.."
CHROMASDR_NO84_IQ="$directory/no84.wav" CHROMASDR_TEST_FILTER='NO-84' scripts/replay-tests.sh
