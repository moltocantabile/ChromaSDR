#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5", "scipy==1.18.1"]
# ///
"""Loop broadcast, packet or synthetic paging signals through the ChromaSDR rtl_tcp receiver."""

import argparse
import hashlib
from pathlib import Path
import select
import socket
import struct
import time
from urllib.request import urlopen
import wave

import numpy as np
from scipy.signal import resample_poly

URL = "https://www.cl.cam.ac.uk/teaching/1213/DSP/iq-fm-96M-240k.dat"
SIZE = 38_400_000
SHA256 = "fcb91ec09028daa57a04f97aa381565e7f6343b0750f5998dccd6e7b294f32be"
CENTER, RATE, BLOCK = 96_000_000, 2_048_000, 16_384
BLANK = b"\x7f\x80" * BLOCK


def recording(path):
    with path.open("rb") if path else urlopen(URL, timeout=60) as source:
        raw = source.read(SIZE + 1)
    if len(raw) != SIZE or hashlib.sha256(raw).hexdigest() != SHA256:
        raise SystemExit("Expected the original Cambridge 96 MHz recording. Size or SHA-256 mismatch.")
    iq = np.frombuffer(raw, dtype="<c8")
    # Convert 240 kS/s complex Float32 to unsigned interleaved bytes at 2.048 MS/s.
    samples = resample_poly(iq, 128, 15).view(np.float32)
    samples *= 116 / np.abs(iq).max()
    samples += 127.5
    np.rint(samples, out=samples)
    np.clip(samples, 0, 255, out=samples)
    return memoryview(samples.astype(np.uint8))


def satellite_iq(path):
    # Eight seconds from SDRangel's NO-84 baseband example, three complete packets.
    with path.open("rb") as source:
        if source.seek(0, 2) != 4_895_352:
            raise SystemExit("Expected the original SDRangel NO-84 WAV.")
        source.seek(0)
        if hashlib.file_digest(source, "sha256").hexdigest() != "05b042c4a365f45a883e56a4410122ed099e1cea99a6ba900a0dc74578486c21":
            raise SystemExit("NO-84 WAV checksum mismatch.")
    with wave.open(str(path)) as source:
        source.setpos(6 * 24_000)
        iq = np.frombuffer(source.readframes(8 * 24_000), "<i2").astype(np.float32).view(np.complex64)
    iq = resample_poly(iq, 256, 3)
    iq *= 117 / np.abs(iq).max()
    return memoryview(np.rint(iq.view(np.float32) + 127.5).astype(np.uint8))


def packet_fm(path):
    # Independently FM-modulate a complete WA8LMF track 3 Mic-E beacon.
    with wave.open(str(path)) as source:
        source.setpos(5 * 48_000)
        pcm = source.readframes(3 * 48_000)
    if hashlib.sha256(pcm).hexdigest() != "777bb66b8d18ef70ec5a5e6b38a5eb61bbe9f9448ad5cbd25084e36866a29816":
        raise SystemExit("Expected WA8LMF track 3 converted to mono 48 kHz PCM16.")
    audio = np.frombuffer(pcm, "<i2") / 32768
    phase = 2 * np.pi * 5_000 / RATE * np.cumsum(resample_poly(audio, 128, 3))
    phase -= np.arange(len(phase)) * np.remainder(phase[-1], 2 * np.pi) / len(phase)
    iq = np.exp(1j * phase).astype(np.complex64)
    return memoryview(np.rint(iq.view(np.float32) * 100 + 127.5).astype(np.uint8))


def paging_fsk(baud):
    # Synthetic calls only. The last message spans the second batch sync word.
    words = np.full(34, 0x7a89c197, dtype=">u4")
    words[[0, 17]] = 0x7cd215d8
    words[1] = 0x061a9662  # tone
    words[7:9] = [0x061a8514, 0xc261572c]  # 12345
    words[15:17] = [0x061a98b1, 0xe11293ac]  # CHROMA SDR
    words[18:21] = [0xfcd9847a, 0xa0b297ec, 0x94b8030b]
    bits = np.concatenate((np.tile([1, 0], 288), np.unpackbits(words.view(np.uint8))))
    # Leave at least a second of unmodulated carrier. Whole seconds fit the replay blocks.
    frequency = np.full(192_000 * (len(bits) // baud + 2), 230.0)
    indices = np.arange(len(bits) * 192_000 // baud) * baud // 192_000
    frequency[:len(indices)] += (1 - 2 * bits[indices]) * 4_500
    phase = 2 * np.pi / 192_000 * np.cumsum(frequency)
    iq = resample_poly(np.exp(1j * phase).astype(np.complex64), 32, 3)
    return memoryview(np.rint(iq.view(np.float32) * 100 + 127.5).astype(np.uint8))


def replay(client, iq, frequency, name):
    client.settimeout(2)
    client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    client.sendall(struct.pack("!4sII", b"RTL0", 4, 22))
    pending = bytearray()
    center = rate = offset = 0
    deadline = time.monotonic()
    while True:
        wait = max(0, deadline - time.monotonic()) if center and rate else None
        if select.select([client], [], [], wait)[0]:
            data = client.recv(1024)
            if not data:
                return
            pending.extend(data)
            previous = center, rate
            while len(pending) >= 5:
                command, value = struct.unpack_from("!BI", pending)
                del pending[:5]
                if command == 1:
                    center = value
                elif command == 2:
                    rate = value
            if previous != (center, rate):
                offset = 0
                deadline = time.monotonic()
                signal = name if (center, rate) == (frequency, RATE) else "blank"
                print(f"{center} Hz, {rate} samples/s, {signal}", flush=True)
            continue
        if (center, rate) == (frequency, RATE):
            client.sendall(iq[offset:offset + 2 * BLOCK])
            offset = (offset + 2 * BLOCK) % len(iq)
        else:
            client.sendall(BLANK)
        # Keep absolute deadlines without sending a backlog after a long pause.
        deadline = max(deadline + BLOCK / min(rate, RATE), time.monotonic() - 0.008)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("file", nargs="?", type=Path, help="Original iq-fm-96M-240k.dat (default downloads it)")
    source.add_argument("--no84", type=Path, metavar="WAV", help="SDRangel NO-84 WAV-IQ")
    source.add_argument("--wa8lmf", type=Path, metavar="WAV", help="WA8LMF track 3 mono 48 kHz PCM16")
    source.add_argument("--pocsag", type=int, choices=[512, 1200, 2400], help="Synthetic direct 2-FSK at this baud")
    parser.add_argument("--port", type=int, default=1234, help="Local port (default 1234, 0 picks a free port)")
    args = parser.parse_args()
    if not 0 <= args.port <= 65535:
        parser.error("Port must be between 0 and 65535.")
    if args.no84:
        iq, frequency, name, mode = satellite_iq(args.no84), 145_825_000, "NO-84", "FM + AX.25"
    elif args.wa8lmf:
        iq, frequency, name, mode = packet_fm(args.wa8lmf), 144_390_000, "WA8LMF", "FM + AX.25"
    elif args.pocsag:
        iq, frequency, name = paging_fsk(args.pocsag), 152_840_000, "Synthetic POCSAG"
        mode = f"FM + POCSAG {args.pocsag} baud"
    else:
        iq, frequency, name, mode = recording(args.file), CENTER, "BBC Camb", "WFM"
    with socket.create_server(("127.0.0.1", args.port)) as server:
        print(f"Connect Radio → rtl_tcp at 127.0.0.1:{server.getsockname()[1]}", flush=True)
        print(f"Use {frequency / 1e6:g} MHz, {RATE} samples/s, 0 ppm, {mode}. Tune to 97.5 MHz for blank I/Q. Ctrl-C stops.", flush=True)
        while True:
            client, _ = server.accept()
            with client:
                try:
                    replay(client, iq, frequency, name)
                except (ConnectionError, TimeoutError):
                    pass


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\nReplay stopped.")
    except (OSError, wave.Error, EOFError) as error:
        raise SystemExit(str(error)) from error
