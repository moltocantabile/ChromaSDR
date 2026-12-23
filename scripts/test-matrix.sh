#!/bin/bash
# Compile once and exercise the default, native UI, replay and optional hardware cases.
set -euo pipefail

usage() {
    echo "Usage: $0 [--bin-dir PATH] [--hardware SECONDS] [--logs DIR]"
    echo "Runs recorded fixtures (downloads missing sources), UI, offline audio and stress tests."
    echo "Hardware adds RTL-SDR and Pluto reception, control and recording checks."
}

bin=
seconds=
logs=
while (($#)); do
    case $1 in
        --help|-h) usage; exit ;;
        --bin-dir) bin=${2:?Expected a directory of built executables} ;;
        --hardware)
            seconds=${2:-}
            if ! [[ $seconds =~ ^[1-9][0-9]{0,4}$ ]] || ((seconds > 86400)); then
                echo "Hardware duration must be 1–86400 seconds." >&2
                exit 2
            fi ;;
        --logs) logs=${2:?Expected a log directory} ;;
        *) usage >&2; exit 2 ;;
    esac
    shift 2
done

cd "$(dirname "$0")/.."
if [[ -z "$bin" ]]; then
    swift build -c release
    bin=$(swift build -c release --show-bin-path)
fi
bin=$(cd "$bin" && pwd)
programs=("$bin"/{ChromaSDRTests,ChromaSDRControlCLI,ChromaSDRAudioProbe,ChromaSDRStress})
if [[ -n "$seconds" ]]; then programs+=("$bin/ChromaSDRProbe"); fi
if [[ -z ${CHROMASDR_HAMLIB_RIGCTL:-} ]] && command -v rigctl >/dev/null; then
    CHROMASDR_HAMLIB_RIGCTL=$(command -v rigctl)
fi
if [[ -n ${CHROMASDR_HAMLIB_RIGCTL:-} ]]; then
    export CHROMASDR_HAMLIB_RIGCTL
    programs+=("$CHROMASDR_HAMLIB_RIGCTL")
else
    unset CHROMASDR_HAMLIB_RIGCTL
    echo "SKIP external Hamlib client. Set CHROMASDR_HAMLIB_RIGCTL to a rigctl executable."
fi
for program in "${programs[@]}"; do
    [[ -f "$program" && -x "$program" ]] || { echo "Missing executable $program" >&2; exit 2; }
done
mkdir -p "${logs:-dist/validation}"
logs=$(mktemp -d "${logs:-dist/validation}/matrix.XXXXXXXX")
echo "Logs: $logs"
shasum -a 256 "${programs[@]}" >"$logs/binaries.sha256"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/chromasdr-matrix.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT

# Inherited filters or fixture settings must never narrow the baseline, double-count
# a replay or unexpectedly acquire hardware.
unset CHROMASDR_TEST_FILTER CHROMASDR_CONTROL_HARDWARE CHROMASDR_SOAK_SECONDS CHROMASDR_UI_SMOKE
unset CHROMASDR_PLUTO_STREAM_HARDWARE CHROMASDR_PLUTO_STREAM_RATE_HZ CHROMASDR_PLUTO_STREAM_SECONDS
unset CHROMASDR_AX25_AUDIO_DIR CHROMASDR_SSTV_AUDIO_DIR CHROMASDR_INTERCHANGE_DIRECTORY CHROMASDR_RDS_SUSTAINED
unset CHROMASDR_NO84_IQ
export CHROMASDR_TEST_RUNNER="$bin/ChromaSDRTests"
runner=$CHROMASDR_TEST_RUNNER
for key in CHROMASDR_TEST_RUNNER CHROMASDR_RDS_CAMBRIDGE_IQ CHROMASDR_RDS_CAMBRIDGE_WIDEBAND_IQ \
    CHROMASDR_MOTION_RADAR_DIR CHROMASDR_SOAK_RTL_HZ CHROMASDR_HAMLIB_RIGCTL; do
    if [[ -n ${!key:-} ]]; then printf '%s=%q\n' "$key" "${!key}" >>"$logs/commands.log"; fi
done

# A zero exit alone can hide a probe that returned no measurements.
field_matches() {
    [[ $(/usr/bin/plutil -extract "$2" raw "$1") == "$3" ]]
}

check_report() {
    local label=$1 log=$2
    case "$label" in
        audio-*)
            field_matches "$log" success true && field_matches "$log" realTimeRequested false || return 1
            if [[ $label == audio-udp ]]; then
                field_matches "$log" udpLoopback.status pass
                return
            fi
            [[ -s "$scratch/$label/dist/audio-probe.wav" ]] && field_matches "$log" offline.status pass || return 1
            case "$label" in
                audio-mono) field_matches "$log" mode tone && field_matches "$log" offline.channels 1 ;;
                audio-stereo) field_matches "$log" mode tone && field_matches "$log" offline.channels 2 ;;
                audio-wfm) field_matches "$log" wfmStereo.status pass && field_matches "$log" wfmStereo.pilotLocked true ;;
                *) return 1 ;;
            esac ;;
        stress|recording)
            field_matches "$log" ok true && field_matches "$log" verified_recordings 4 ;;
        ota-analysis)
            field_matches "$log" 100ms.candidate true && field_matches "$log" 250ms.candidate true &&
                field_matches "$log" noise.baseline_ok true && field_matches "$log" stale.candidate false &&
                field_matches "$log" weak.coherent_candidate true && field_matches "$log" mistimed.coherent_candidate false &&
                field_matches "$log" planner true && field_matches "$log" monitor true && field_matches "$log" cleanup true ;;
        rtl-direct)
            grep -q '^PASS: 16-tone code, in-band drift, erasures, flat null and invalid input$' "$log" ;;
        rtl-fundamental)
            grep -q '^PASS: clock transfer, code distance, soft correction, null and malformed mask$' "$log" ;;
        rtl-oscillator)
            grep -q '^PASS: R820T profile' "$log" &&
                grep -q '^PASS: keyed fourth harmonic' "$log" &&
                grep -q '^PASS: Pluto monitor preamble' "$log" &&
                grep -q '^PASS: fixed, mirror and tracking fixtures$' "$log" ;;
        probe)
            awk '
                /^\[(pluto|rtlSDR)\]$/ { device = $0 }
                /^frames=10 samples=[1-9][0-9]*$/ { frames[device] = 1 }
                /^queue_dropped_samples=0 gaps=0$/ { clean[device] = 1 }
                END { exit !(frames["[pluto]"] && clean["[pluto]"] && frames["[rtlSDR]"] && clean["[rtlSDR]"]) }
            ' "$log" ;;
        *) return 1 ;;
    esac
}

failures=0
stage() {
    local label=$1 minimum=$2 log="$logs/$1.log" work=$PWD
    shift 2
    echo "Running $label"
    printf '%q ' "$@" >>"$logs/commands.log"
    printf '\n' >>"$logs/commands.log"
    # The audio probe replaces dist/audio-probe.wav relative to its working directory.
    if [[ $label == audio-* ]]; then
        work="$scratch/$label"
        mkdir "$work"
    fi
    if (cd "$work" && "$@") >"$log" 2>"$log.stderr"; then
        if ((minimum == 0)); then
            if check_report "$label" "$log"; then
                echo "PASS $label"
                return
            fi
        # Interchange also prints independent Python results after the Swift summary.
        elif awk -v min="$minimum" -v phase="$label" '
            /^PASS (receiver|recording|spectrum|duplex lab|control API) UI / { ++ui }
            /^PASS rigctld external Hamlib client / { ++hamlib }
            /^PASS / && !summary { print; ++n }
            /^PASS (ci8|ci16_le|cf32_le|pcm16|float32) export / && summary { exports[$2] = 1 }
            /^[0-9]+\/[0-9]+ tests passed$/ {
                split($1, totals, "/"); ++summary
            }
            END {
                if (summary != 1 || n < min || n != totals[1] || n != totals[2]) exit 1
                if (phase == "interchange" && length(exports) != 5) exit 1
                if (phase == "default-ui" && (n - ui - hamlib < min || ui < 8 ||
                    (ENVIRON["CHROMASDR_HAMLIB_RIGCTL"] && !hamlib))) exit 1
            }
        ' "$log" >>"$logs/cases.txt"; then
            grep ' tests passed$' "$log"
            return
        fi
    fi
    echo "FAIL $label ($log)" >&2
    tail -10 "$log" >&2
    tail -10 "$log.stderr" >&2
    failures=$((failures + 1))
}

# At least the 4101420 default suite in addition to the offscreen and external cases.
stage default-ui 871 env -u CHROMASDR_RDS_CAMBRIDGE_IQ -u CHROMASDR_RDS_CAMBRIDGE_WIDEBAND_IQ \
    -u CHROMASDR_MOTION_RADAR_DIR CHROMASDR_UI_SMOKE=1 "$runner"
stage audio-mono 0 "$bin/ChromaSDRAudioProbe"
stage audio-stereo 0 "$bin/ChromaSDRAudioProbe" --stereo
stage audio-wfm 0 "$bin/ChromaSDRAudioProbe" --wfm-stereo
stage audio-udp 0 "$bin/ChromaSDRAudioProbe" --udp-loopback
stage rds 3 env CHROMASDR_RDS_SUSTAINED=1 scripts/rds-broadcast.sh --wideband
stage packet 7 scripts/ax25-broadcast.sh ${CHROMASDR_AX25_ISO:+"$CHROMASDR_AX25_ISO"}
stage packet-iq 1 scripts/ax25-iq.sh ${CHROMASDR_NO84_ZIP:+"$CHROMASDR_NO84_ZIP"}
stage sstv 3 scripts/sstv-replay.sh ${CHROMASDR_SSTV_ORIGINALS:+"$CHROMASDR_SSTV_ORIGINALS"}
stage radar 3 scripts/motion-replay.sh
stage interchange 5 uv run --python 3.12 scripts/interchange-replay.py --runner "$runner"
stage ota-analysis 0 scripts/ota-validation.sh --self-test
stage rtl-oscillator 0 uv run --python 3.12 --with numpy python -B scripts/rtl-lo-check.py --self-test
stage rtl-direct 0 uv run --python 3.12 --with numpy python -B scripts/rtl_lo_direct.py --self-test
stage rtl-fundamental 0 uv run --python 3.12 --with numpy python -B scripts/rtl_lo_fundamental.py --self-test
stage stress 0 "$bin/ChromaSDRStress" --device simulator --sessions 2 --cycles 2 --seconds 1 --record-dir "$scratch/sim"
if [[ -n "$seconds" ]]; then
    stage probe 0 "$bin/ChromaSDRProbe" --parallel --frames 10 --seconds 3
    stage controls 3 env CHROMASDR_CONTROL_HARDWARE=both CHROMASDR_TEST_FILTER='control API hardware' "$runner"
    stage soak 1 env CHROMASDR_SOAK_SECONDS="$seconds" CHROMASDR_SOAK_MODE="${CHROMASDR_SOAK_MODE:-wfm}" \
        CHROMASDR_TEST_FILTER='radio soak hardware' caffeinate -i "$runner"
    stage recording 0 "$bin/ChromaSDRStress" --device both --cycles 2 --seconds 2 --record-dir "$scratch/live"
else
    echo "Hardware not requested. Use --hardware SECONDS to include both radios."
fi

touch "$logs/cases.txt"
LC_ALL=C sort "$logs/cases.txt" | uniq -d >"$logs/duplicates.txt"
if [[ -s "$logs/duplicates.txt" ]]; then
    echo "Repeated cases in $logs/duplicates.txt" >&2
    failures=$((failures + 1))
fi
if ((failures)); then
    echo "$failures failed checks. See $logs." >&2
    exit 1
fi
echo "$(awk 'END {print NR}' "$logs/cases.txt") distinct Swift cases passed. Auxiliary checks passed."
