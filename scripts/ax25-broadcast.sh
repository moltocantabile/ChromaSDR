#!/bin/bash
set -euo pipefail

# Replay WA8LMF's off-air APRS tracks and controls. Optional argument: local disc image.
if [[ $# -gt 1 || ( $# -eq 1 && "${1:0:1}" == - ) ]]; then
    echo "Usage: $0 [TNC_Test_2.iso]" >&2
    exit 2
fi

directory=$(mktemp -d "${TMPDIR:-/tmp}/chromasdr-ax25.XXXXXXXX")
trap 'rm -rf "$directory"' EXIT
iso="$directory/TNC_Test_2.iso"
if [[ $# -eq 1 ]]; then
    /usr/bin/head -c 253849601 <"$1" >"$iso"
else
    # The publisher serves HTTP. Verify the exact image before extracting any data.
    curl --fail --silent --show-error --max-time 360 --max-filesize 253849600 \
        --output "$iso" http://wa8lmf.net/TNCtest/TNC_Test_2.iso
fi
expected=28a115891ba94aa9df9fe00abfe17dde190804f2013647c118b38225fc69e09c
if [[ $(/usr/bin/shasum -a 256 <"$iso") != "$expected  -" ]]; then
    echo "WA8LMF test disc checksum mismatch." >&2
    exit 1
fi
for track in 1 2 3 4 5; do
    /usr/bin/tar -xOf "$iso" "Audio-Tracks/0${track}*.flac" >"$directory/input.flac"
    /usr/bin/afconvert "$directory/input.flac" "$directory/$track.wav" -f WAVE -d LEI16@48000 -c 1 -m 0 --dither 0
done

cd "$(dirname "$0")/.."
CHROMASDR_AX25_AUDIO_DIR="$directory" CHROMASDR_TEST_FILTER='WA8LMF' scripts/replay-tests.sh
