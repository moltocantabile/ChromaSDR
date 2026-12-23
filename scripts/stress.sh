#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

device="${STRESS_DEVICE:-simulator}"
slices="${STRESS_SLICES:-1}"
for ((index = 1; index <= $#; index++)); do
  case "${!index}" in
    --slices)
      value_index=$((index + 1))
      slices="${!value_index:-}"
      ;;
    --device)
      value_index=$((index + 1))
      device="${!value_index:-}"
      ;;
  esac
done

device="$(printf '%s' "$device" | tr '[:upper:]' '[:lower:]')"

sessions="${STRESS_SESSIONS:-2}"
if [[ ( "$slices" == "2" || "$device" == "rtlsdr" || "$device" == "pluto" ) && -z "${STRESS_SESSIONS:-}" ]]; then
  sessions=1
fi

args=(
  --device "$device"
  --seconds "${STRESS_SECONDS:-5}"
  --fft-size "${STRESS_FFT_SIZE:-2048}"
  --sessions "$sessions"
  --slices "$slices"
  --cycles "${STRESS_CYCLES:-3}"
)

if [[ -n "${STRESS_FREQUENCY:-}" ]]; then
  args+=(--frequency "$STRESS_FREQUENCY")
fi
if [[ -n "${STRESS_RATE:-}" ]]; then
  args+=(--rate "$STRESS_RATE")
fi
if [[ -n "${STRESS_RECORD_DIR:-}" ]]; then
  args+=(--record-dir "$STRESS_RECORD_DIR")
fi
if [[ -n "${STRESS_TIMEOUT:-}" ]]; then
  args+=(--timeout "$STRESS_TIMEOUT")
fi

swift_command=(swift run)
if [[ "$device" != "simulator" ]]; then
  swift_command+=(-c release)
fi

exec "${swift_command[@]}" ChromaSDRStress "${args[@]}" "$@"
