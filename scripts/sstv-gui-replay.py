#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5"]
# ///
"""Paced loopback-only rtl_tcp for ChromaSDR. Robot 36 FM with four known bars."""
import argparse
from itertools import cycle
import select
import socket
import struct
import time

import numpy as np


def modulate(segments, rate):
    hz = np.concatenate([np.full(round(rate * millis / 1000), frequency)
                         for millis, frequency in segments])
    audio = np.sin(np.cumsum(hz) * (2 * np.pi / rate))
    phase = np.cumsum(audio) * (2 * np.pi * 4_500 / rate)
    iq = np.column_stack([np.cos(phase), np.sin(phase)])
    return np.rint(127.5 + iq * 100).astype(np.uint8).tobytes()


def color_bars(rate):
    # Robot 36, 7 LSB-first VIS bits plus even parity. Y uses 88 ms and
    # alternating Cr, Cb use 44 ms each. RGB target red, green, blue, white.
    header = [(300, 1900), (10, 1200), (300, 1900), (30, 1200)]
    header += [(30, 1100 if b else 1300) for b in (0, 0, 0, 1, 0, 0, 0, 1)]
    header += [(30, 1200)]
    pair = []
    for separator, chroma in [(1500, [1, .0813, .4187, .5]), (2300, [.3313, .1687, 1, .5])]:
        pair += [(9, 1200), (3, 1900)]
        pair += [(22, 1500 + 800 * y) for y in (.299, .587, .114, 1)]
        pair += [(4.5, separator), (1.5, 1900)]
        pair += [(11, 1500 + 800 * c) for c in chroma]
    # Keep only the VIS header, one pair of lines and 10 ms of carrier in memory.
    carrier = memoryview(bytes([228, 128]) * (rate // 100))
    leader = memoryview(modulate(header, rate))
    lines = memoryview(modulate(pair, rate))
    return cycle([carrier] * 200 + [leader] + [lines] * 120 + [carrier] * 300)


def serve(client, target):
    client.settimeout(5)
    client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    client.sendall(struct.pack("!4sII", b"RTL0", 4, 22))
    pending = bytearray()
    center = rate = offset = 0
    stream = None
    deadline = time.monotonic()
    while True:
        wait = max(0, deadline - time.monotonic()) if center and rate else None
        if select.select([client], [], [], wait)[0]:
            chunk = client.recv(1024)
            if not chunk:
                return
            pending += chunk
            previous = center, rate
            while len(pending) >= 5:
                cmd, value = struct.unpack_from("!BI", pending)
                del pending[:5]
                if cmd == 1:
                    center = value
                if cmd == 2:
                    rate = value
            if (center, rate) != previous:
                stream = color_bars(rate) if center == target and rate in (1_024_000, 2_048_000) else None
                print(f"{center} Hz {rate} S/s — {'Robot 36' if stream else 'blank'}", flush=True)
                deadline, offset = time.monotonic(), 0
            continue
        if stream is None:
            data = b"\x80\x7f" * 8192
        else:
            if offset == 0:
                segment = next(stream)
            data = segment[offset:offset + 16384]
            offset = (offset + len(data)) % len(segment)
        client.sendall(data)
        deadline = max(deadline + len(data) / (2 * min(rate, 3_200_000)), time.monotonic() - .008)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=19536)
    parser.add_argument("--center", type=int, default=145_800_000, help="Receiver frequency in Hz")
    args = parser.parse_args()
    if not 0 <= args.port <= 65535 or not 0 < args.center <= 0xffffffff:
        parser.error("Expected a TCP port in 0…65535 and a positive 32-bit center frequency in Hz.")
    try:
        with socket.create_server(("127.0.0.1", args.port)) as server:
            print(f"rtl_tcp 127.0.0.1:{server.getsockname()[1]}  {args.center/1e6:g} MHz  1.024 or 2.048 MS/s  0 ppm  Mode → SSTV", flush=True)
            while True:
                client, address = server.accept()
                with client:
                    try:
                        serve(client, args.center)
                    except (ConnectionError, TimeoutError):
                        pass
    except KeyboardInterrupt:
        pass
