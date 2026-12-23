# Python console

Select a receiver or transmitter and open the terminal icon in the toolbar. Check the console header for the active radio and frequency. Choose an example or paste Python, then press **Run**. A script has your file and network access. Use trusted code.

Each run loads Python 3.11–3.15 in a fresh process. Set `CHROMASDR_LIBPYTHON` to the absolute path of a CPython shared library to try it first. See [driver locations](hardware-setup.md#driver-locations) for search order. **Stop** kills the current Python process group even during a blocking call. During radio operations, Stop cancels the rest of the sequence and shuts down a send in progress. A completed action, such as a file write or a transmitted packet, cannot be undone.

## Read the active pane

`chromasdr` holds a snapshot from the start of the run. Use `print` for the console and `result` for a short summary. The spectrum can be empty before reception starts.

```python
import chromasdr as radio

print(radio.devices, radio.capture_directory)
print(radio.center_frequency_hz, radio.sample_rate_hz)
if radio.spectrum:
    radio.result(f"Peak {max(radio.spectrum):.1f} dBFS")
```

Commands submitted with `submit` run in order after Python returns successfully. A Python exception discards the queue. Inspect **Radio Commands** for the actual outcome of a request. An exception during command execution stops the sequence.

## Receiver commands

Use `tune` with `center_frequency_hz`, `set_sample_rate` with `sample_rate_hz`, or `capture` with `duration_seconds`. Start reception before a [timed capture](receiver-workspace.md#record). Each capture writes a separate file.

```python
import chromasdr as radio

radio.submit({"op": "tune", "payload": {"center_frequency_hz": 107_500_000}})
radio.submit({"op": "capture", "payload": {"duration_seconds": 0.5}})
```

## Send a sequence

Select **Transmitter**, choose the radio and physical output path, set the source, frequency and levels, then check **Preview**. In the console, **Examples → Transmit a Sequence** uses the pane settings. Running the following script sends two carriers at the selected frequency. The wait starts after the first transmission shuts down.

```python
import chromasdr as radio

for i in range(2):
    if i:
        radio.submit({"op": "wait", "payload": {"duration_seconds": 0.7}})
    radio.submit({"op": "transmit", "payload": {
        "source": "carrier", "duration_seconds": 0.2
    }})
```

For the [RTL Oscillator](duplex-ui.md#rtl-oscillator) device, the same carrier example works. Supported source names are `carrier`, `alternating`, `sweep`, `pattern`, `fsk`, `fundamental`, `binary`, `cw`, `rtty` and `ax25`. Use `text` for messages, `center_frequency_hz` for the oscillator, and `mode` or `duration_seconds` for timing. Choose the symbol rate, format and spacing in the pane. The oscillator has no digital sample clock, so `sample_rate_hz` in the context is zero. Gain, peak, sample rate, audio tone and file path overrides are rejected.

The app prepares the sequence before starting the first transmission. Each step inherits the selected pane settings independently. The [output limits](duplex-ui.md) apply at send time. Use `wait` for pauses between transmissions. Python's `time.sleep` delays the script itself. Device setup and shutdown add time to each step.

| Payload field | Meaning |
| --- | --- |
| `duration_seconds` | Positive duration. A short waveform can use burst mode. Longer sends use a sample-limited stream. |
| `mode` | Use instead of a duration. `once` plays a file, message, image or packet once. `continuous` runs until Stop and must be the last command. |
| `center_frequency_hz`, `sample_rate_hz` | Requested channel and rate in Hz. A paired transmitter shares its receiver’s rate. |
| `gain_db`, `peak_dbfs` | Radio gain and digital peak. Select the physical connection in the pane. |
| `source` | `carrier`, `two_tone`, `cw`, `rtty`, `binary`, `am`, `nfm`, `wfm`, `dsb`, `usb`, `lsb`, `iq`, `ax25`, `robot36`, `pd120` or `silence`. Zero I/Q still activates RF hardware. |
| `tone_hz` | Audio test tone for a modulated source. |
| `path` | Absolute path to an audio file, I/Q recording or SSTV image. |
| `text` | CW, RTTY, binary or AX.25 message. |

To measure a carrier on an independent radio from a shell, see [OTA validation](hardware-setup.md#ota-validation).
