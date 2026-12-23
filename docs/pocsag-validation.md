# POCSAG direct FSK validation

Use the synthetic signal below to exercise the real rtl_tcp input, FM discriminator and POCSAG registry. It uses an in-memory signal served on localhost. No pager traffic, radio or antenna is needed.

```sh
CHROMASDR_TEST_FILTER=POCSAG swift run -c release ChromaSDRTests
uv run --python 3.12 scripts/rds-gui-replay.py --pocsag 1200
```

Connect to the displayed port with **Remote → rtl_tcp**, select **152.840 MHz**, **2,048,000 samples/s**, **0 ppm** and **FM**. Under **Decoders → POCSAG**, choose **1200 baud** and enable the decoder. One burst repeats every three seconds. Use Ctrl-C to stop the server. Repeat with `--pocsag 512` and `--pocsag 2400` and the corresponding baud settings.

| RIC (decimal) | GUI (hex) | Function | Expected result |
|---:|---|---:|---|
| 100000 | 00186A0 | 2 | Tone-only call |
| 100003 | 00186A3 | 0 | 12345 |
| 100007 | 00186A7 | 3 | CHROMA SDR |

## Signal and checks

Each burst has a 576-bit alternating preamble followed by two batches. Each batch contains its sync word and eight pairs of codewords. The last address uses frame seven. The text crosses the second sync word. The [ITU-R M.584-2 format](https://www.itu.int/dms_pubrec/itu-r/rec/m/R-REC-M.584-2-199711-I!!PDF-E.pdf) carries the least significant bit of each character first. The decoder checks parity and BCH before exposing a payload. It treats a new address or idle word without intervening message words as a tone-only call. For messages it assumes numeric data on functions 0/1 and alphanumeric data on 2/3. It preserves the original function for systems with different assignments.

The direct FSK path needs the final 16 alternating preamble bits and a complete sync word to acquire a burst. The decoder recognizes both polarities and requires the next sync word at the expected batch boundary. Lost sync or a bad codeword discards incomplete text. The older audio FSK mode retains its 1200/2200 Hz detector and eight-word framing for compatibility.

The release suite passed 39/39 POCSAG-related tests, including direct discriminator levels, interrupted and damaged messages, recovery of legacy audio FSK and I/Q through `ReceiverProcessor` with the background registry. The I/Q test uses 192 kS/s, ±4.5 kHz deviation, a 230 Hz carrier offset, both polarities and ±1.5% clock error. The loopback tool resamples to unsigned 8-bit I/Q at 2.048 MS/s. Two successive loops at each rate recovered all six calls with zero BCH failures in the FM decoder.

In the app, the 1200-baud loop produced all three calls. Switching the receiver to 2400 baud cleared the list and produced no spurious messages. Returning to 1200 baud recovered the calls again. The remote pane reported 73,465,856 samples at 99.9% of the requested rate and zero loss. This test used the local synthetic source throughout.

## Independent reference

[multimon-ng 1.6.2](https://github.com/EliasOenal/multimon-ng/tree/0722194b7739748e49f18ac1fc76f236d4ca390d) recovered all three synthetic calls at each baud rate with error correction disabled. The reference below low-pass filters and resamples the complex loopback data to 22,050 Hz, then uses phase differences for FM. It stops at the end of the 1,664-bit burst. Including the long unmodulated carrier between loops can produce extra empty zero-address pages in the reference decoder.

```sh
uv run --python 3.12 --with numpy==2.5.5 --with scipy==1.18.1 python - <<'PY'
import runpy, subprocess
import numpy as np
from scipy.signal import resample_poly
generate = runpy.run_path("scripts/rds-gui-replay.py")["paging_fsk"]
for baud in (512, 1200, 2400):
    raw = np.frombuffer(generate(baud), np.uint8).astype(np.float32)
    iq = (raw - 127.5).view(np.complex64)
    y = resample_poly(iq, 441, 40960)
    fm = np.angle(y[1:] * y[:-1].conj())
    pcm = np.round(fm[:1664 * 22050 // baud + 20] * 14000).astype("<i2")
    subprocess.run(["multimon-ng", "-q", "-c", "-a", f"POCSAG{baud}", "-b", "0", "-t", "raw", "-"],
                   input=pcm.tobytes(), check=True)
PY
```
