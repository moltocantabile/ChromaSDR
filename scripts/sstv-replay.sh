#!/bin/bash
set -euo pipefail

# Fetch only on explicit invocation. With a directory argument use local originals only.
if [[ $# -gt 1 || ( $# -eq 1 && ! -d "$1" ) ]]; then
    echo "Usage: $0 [directory-of-original-files]" >&2
    exit 2
fi
source_dir=${1:-}
directory=$(mktemp -d "${TMPDIR:-/tmp}/chromasdr-sstv.XXXXXXXX")
trap 'rm -rf "$directory"' EXIT

fixture() {
    local url=$1 bytes=$2 digest=$3 name=${1##*/}
    local out="$directory/$name"
    if [[ -n "$source_dir" ]]; then
        /usr/bin/head -c "$((bytes + 1))" <"$source_dir/$name" >"$out"
    else
        curl --fail --silent --show-error --proto '=https' --max-time 90 --max-filesize "$bytes" "$url" |
            /usr/bin/head -c "$((bytes + 1))" >"$out"
    fi
    if [[ $(wc -c <"$out") -ne $bytes || $(/usr/bin/shasum -a 256 <"$out") != "$digest  -" ]]; then
        echo "Unexpected size or SHA-256 for $name" >&2
        exit 1
    fi
}

iss=ISS_2009-08-04_13-35UTC_DD1US
fixture "https://www.dd1us.de/sounds/${iss}_no1.wav" 420582 caa83487031f95641aa941082cf4c491f121515017b8c8b54790ee589085c5ac
fixture "https://www.dd1us.de/sounds/${iss}_no2.wav" 859700 6b919b9a9f4ecca8664dff134d3a4274e7a577f4f0a6b758cbde2f8bf2424956
fixture "https://www.dd1us.de/images/${iss}_no2.jpg" 68248 684938495828f11775fbf6e7f644db0b144f51104767248bb3cdf4b047128efc
fixture https://r4uab.ru/content/uploads/2017/04/ARISSat-1.mp3 2571494 b818deee427dcbd361a0c852adb55de6dfe0c299e128169b7b6e4086b3ae5c13
fixture https://www.dk3wn.info/images/arissat_sstv_no1.jpg 42840 a71a3af351a23759dc1eb7f20f13ce9cd85d76a9952c97daec3eb940cf9d851f
fixture https://sstv.org.uk/samples/modes/robot-r36/sample.flac 1373946 36cfdb93d142ed706b5bf9c3fdb8e0bd1e8042a2cc9b25a505d96b0cd2679a7a
fixture https://sstv.org.uk/samples/modes/robot-r36/test-card.png 12384 0a43bcbaaaa9d328a8ab9b843c493f9914200feead23dd3b0743a32437ca0e66

convert_audio() {
    /usr/bin/afconvert "$directory/$1" "$directory/$2.wav" -f WAVE -d LEI16@48000 -c 1 --dither 0
}

convert_audio "${iss}_no1.wav" partial
convert_audio "${iss}_no2.wav" iss
convert_audio ARISSat-1.mp3 arissat
convert_audio sample.flac card

cd "$(dirname "$0")/.."
CHROMASDR_SSTV_AUDIO_DIR="$directory" CHROMASDR_TEST_FILTER='SSTV replay' scripts/replay-tests.sh
mkdir -p dist/validation/sstv
cp "$directory/iss.png" "$directory/arissat.png" dist/validation/sstv/
echo "Saved dist/validation/sstv/{iss,arissat}.png"
