#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Default: offline direct-tone WAV. Synthetic stereo: --wfm-stereo [--run].
# UDP loopback: --udp-loopback (mono and stereo, no speaker or external network).
# Live receiver: --receiver simulator|rtlsdr --run [--receiver-mode fm|wfm] [--seconds 1...30] [--iq-output DIR].
receiver_mode=0
for argument in "$@"; do
  if [[ "$argument" == "--receiver" ]]; then
    receiver_mode=1
    break
  fi
done

if [[ $receiver_mode -eq 1 ]]; then
  # Debug DSP can overrun the bounded live I/Q queue; the release consumer kept up
  # with zero observed RTL-SDR drops. Direct-tone checks stay on the fast debug path.
  swift build -c release --product ChromaSDRAudioProbe >&2
  bin_dir="$(swift build -c release --product ChromaSDRAudioProbe --show-bin-path)"
  exec "$bin_dir/ChromaSDRAudioProbe" "$@"
fi

exec swift run ChromaSDRAudioProbe "$@"
