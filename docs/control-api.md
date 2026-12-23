# Local Control API

ChromaSDR includes an opt-in HTTP/JSON control API for local automation. It is disabled by default and binds only to `127.0.0.1`.

## Enable

Open **Local Control API** in the toolbar. While the server is off, enter a TCP port from `1` through `65535` (default `8765`), or enter `0` to let macOS choose an available port. Enable the server, then use the port shown in the bound address. If the bind fails, choose a different port and enable again.

Each successful start provides a fresh 256-bit bearer token. Keep it secret. Anyone with the token can control the active receiver while the server is running. To change ports or revoke an old token, disable the listener and enable it again.

The server stops when disabled or when the workspace shuts down. It does not expose transmit, bias-tee, scripting, file, or arbitrary shell endpoints.

## Requests

Send `Authorization: Bearer <token>` with every request. Request bodies are limited to 16 KiB.

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/v1/status` | Active pane, device transport, receive and recording states, tuning, VFO slices, available device readback and live spectrum summary. |
| `POST` | `/v1/tune` | Move the receiver center, preserving all slice offsets. Send `{"frequencyHz":100000000}`. |
| `POST` | `/v1/vfo/tune` | Tune only the selected slice within the current span and device range. Send `{"frequencyHz":100050000}`. |
| `POST` | `/v1/mode` | Set the selected slice's demodulation mode with `{"mode":"fm"}`. |
| `POST` | `/v1/rate` | Set receiver sample rate with `{"sampleRateHz":2048000}`. All slices must fit the new span. Two slices support up to 3.2 MS/s. |
| `POST` | `/v1/squelch` | Set the selected slice's squelch with `{"squelchDBFS":-85}`. |
| `POST` | `/v1/vfo/select` | Select a slice with `{"vfoID":"UUID"}`. Use an ID from `vfoSlices`. |
| `POST` | `/v1/recording/start` | Start audio WAV recording. |
| `POST` | `/v1/recording/stop` | Finish audio WAV recording. |

Commands follow the active pane. Each successful response includes its one-based `paneNumber`, `isReceiving` and `deviceTransport` (`simulator`, `rtlSDR`, `pluto` or `remote`). Earlier v1 servers may omit these fields and the receive diagnostics below. The top-level `centerFrequencyHz` and `sampleRateHz` describe the receiver dial and rate. Find the selected frequency by matching `selectedVFOID` to an entry in `vfoSlices`. During a scan or a pending UI retune, status reports the VFO set's center and sample rate.

Receiver tuning follows the workspace's linked tuning setting. VFO tuning leaves the receiver center, other slices and other panes unchanged. Start the receiver in the app before recording. A retune or a change of selected slice can finalize the current WAV.

To center the receiver at 100 MHz on the default port, enter the bearer token at the hidden prompt, then send the authorization header through standard input.

```bash
printf 'Bearer token (hidden) '
read -rs CHROMASDR_TOKEN
printf '\n'
printf 'Authorization: Bearer %s\n' "$CHROMASDR_TOKEN" |
  curl --header @- \
       -H 'Content-Type: application/json' \
       -d '{"frequencyHz":100000000}' \
       http://127.0.0.1:8765/v1/tune
```

Errors use a JSON object with `error.code` and `error.message`. The server bounds connections, applies request timeouts, validates values against the active device, and serializes commands on the main actor. Disabling the listener or reaching a timeout cancels queued commands. If the active pane or device changes while a command is applying, the server returns HTTP 409 (`receiver_busy`). The original receiver may already have applied the change. Check the intended pane and its status before retrying after a timeout or conflict.

The status response carries the active input in `readback.input` when the driver reports it. `frequencyRangeHz` describes nominal coverage when known. Use `tuningLimitsHz` for the numeric limits of a tune request. Outside nominal coverage the hardware can still reject a request or report a different oscillator frequency.

## Checking a live retune

After a successful `tune` or `rate` command, poll `status` on the same pane until you see a matching `spectrum.centerFrequencyHz` and `spectrum.sampleRateHz`. The command can finish before the first spectrum arrives. Check that `spectrum.sampleCount` advances between polls to confirm that samples are flowing.

| Field | Meaning |
|---|---|
| `readback` | The last values the device adapter reported after startup or an attempted update, including a failed update. Fields are optional and include `frequencyHz` (LO), `sampleRateHz`, `gainDB` and `bandwidthHz`. LO trim and hardware rounding can make these differ from the dial and requested rate. The simulator and rtl_tcp report their configured settings. |
| `spectrum` | The latest matching spectrum's center and sample rate, the strongest bin's center (`peakFrequencyHz`) and level (`peakDBFS`), and the cumulative complex sample count for this receive session (`sampleCount`). The count spans retunes and resets on restart. The response omits FFT bins and raw samples. |

Both objects are omitted while the receiver is idle, connecting, scanning or applying settings. If the adapter has no usable readback, `readback` remains absent. Set a timeout when polling and check `isReceiving` in case the receiver stops.

## Command-line client

`ChromaSDRControlCLI` uses the same typed API and prints one JSON state object on stdout. It accepts only loopback hosts and reads the token from `CHROMASDR_TOKEN` or `--token-file`. Use `--port` with each command when the bound port differs from `8765`.

```bash
# Use the variable read at the hidden prompt above.
export CHROMASDR_TOKEN
swift run ChromaSDRControlCLI status
swift run ChromaSDRControlCLI --port 8765 tune 100000000
swift run ChromaSDRControlCLI vfo-tune 100050000
swift run ChromaSDRControlCLI mode fm
swift run ChromaSDRControlCLI rate 2048000
swift run ChromaSDRControlCLI squelch -85
swift run ChromaSDRControlCLI select 9D41F2A4-6A17-4E8E-9BB5-2F07B47D744
swift run ChromaSDRControlCLI record-start
swift run ChromaSDRControlCLI record-stop
```

Use `--token-file /secure/path/token` when the token should not enter the process environment. The path must be a regular file no larger than 4 KiB. `--help` documents all commands and exit codes. Client errors are JSON on stderr and never include the bearer token. Responses are bounded before JSON decoding, and task cancellation remains cancellation rather than a transport failure.
