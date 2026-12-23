#!/usr/bin/env python3
# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy==2.5.5"]
# ///
"""Send a Pluto tone sequence and independently verify every burst with RTL I/Q.

Each --frequency-hz supplies an RF target. Append :SECONDS:GAIN_DB:PEAK_DBFS
to override individual settings. --repeat repeats the sequence in order.
--dry-run prints a plan without opening radios. --self-test runs an offline check.
Use release binaries for live measurements.
"""

import argparse
from datetime import datetime, timezone
import importlib
import json
import math
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
verifier = importlib.import_module("verify-ota-iq")
ROOT = Path(__file__).resolve().parents[1]
RATE = 1_024_000


def arguments(argv):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("--frequency-hz", action="append", required=True, metavar="HZ[:SECONDS[:GAIN_DB[:PEAK_DBFS]]]")
    parser.add_argument("--repeat", type=int, default=1, help="Number of passes through all targets")
    parser.add_argument("--duration", type=float, default=os.getenv("OTA_DURATION_SECONDS", "0.10"))
    parser.add_argument("--attenuation", type=float, default=os.getenv("OTA_ATTENUATION_DB", "-40"))
    parser.add_argument("--peak", type=float, default=os.getenv("OTA_PEAK_DBFS", "-20"))
    parser.add_argument("--rtl-gain", type=float, default=os.getenv("OTA_RTL_GAIN_DB", "25"))
    parser.add_argument("--rtl-serial", default=os.getenv("RTL_SERIAL"))
    parser.add_argument("--pluto-serial", default=os.getenv("PLUTO_SERIAL"))
    parser.add_argument("--bin-dir", type=Path, default=ROOT / ".build/release")
    parser.add_argument("--artifacts", type=Path, default=ROOT / "dist/validation")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    if args.repeat < 1 or not -(2**31) <= args.rtl_gain * 10 <= 2**31 - 1:
        parser.error("Use a positive repeat count and representable receiver gain")
    for serial in (args.rtl_serial, args.pluto_serial):
        if serial is not None and (not serial.strip() or serial.startswith("--")):
            parser.error("Invalid serial number")
    steps = []
    for spec in args.frequency_hz:
        try:
            values = [float(field) for field in spec.split(":")]
        except ValueError:
            parser.error(f"Invalid target or setting in {spec!r}")
        if len(values) > 4:
            parser.error("Use HZ[:SECONDS[:GAIN_DB[:PEAK_DBFS]]]")
        hz, duration, gain, peak = values + [args.duration, args.attenuation, args.peak][len(values)-1:]
        if not all(map(math.isfinite, (hz, duration, gain, peak))) or not 0 < hz < 2**32:
            parser.error("Expected an RTL-representable target in Hz and finite settings")
        # Four consecutive 16 ms Hann windows must fit in each measured burst.
        if not 0.08 <= duration <= 0.25:
            parser.error("Use 0.08–0.25 s for the four-window antenna check")
        if not -89.75 <= gain <= -30 or gain * 4 != round(gain * 4) or peak > -20:
            parser.error("Antenna gain must be −89.75 to −30 dB in 0.25 dB steps and peak ≤ −20 dBFS")
        center = round(hz) - 100_000 if hz > 100_000 else round(hz) + 100_000
        rx = [str(args.bin_dir / "ChromaSDRStress"), "--device", "rtlsdr", "--frequency", str(center),
              "--rate", str(RATE), "--seconds", "11", "--rtl-gain", str(args.rtl_gain)]
        tx = [str(args.bin_dir / "ChromaSDRDuplexProbe"), "--burst", "--monitor-rx", "--antenna",
              "--waveform", "tone", "--target-hz", str(hz), "--duration", str(duration),
              "--attenuation", str(gain), "--peak", str(peak)]
        if args.rtl_serial:
            rx += ["--rtl-serial", args.rtl_serial]
        if args.pluto_serial:
            tx += ["--serial", args.pluto_serial]
        steps.append(dict(target_hz=hz, duration_seconds=duration, receiver=rx, transmitter=tx))
    return args, steps


def dump(path, obj):
    path.write_text(json.dumps(obj, default=lambda x: x.item(), allow_nan=False, indent=2) + "\n")


def monitor(log, target, serial):
    fields = dict(re.findall(r"\b(\w+)=([^\s]+)", log))
    if "TX software shutdown completed: burstComplete" not in log or "TX-OFF UNVERIFIED" in log:
        raise ValueError("Missing verified TX shutdown")
    if (fields.get("action") != "burst" or fields.get("setup") != "antenna" or not fields.get("serial")
            or serial and fields["serial"] != serial):
        raise ValueError("Unexpected Pluto setup or identity")
    if float(fields["tx_target_hz"]) != target or float(fields["rx_monitor_hz"]) != target:
        raise ValueError("The configured or monitored target changed")
    readback = float(fields["tx_readback_tone_hz"])
    if not math.isfinite(readback) or abs(readback - target) > 5:
        raise ValueError(f"Tone readback {readback} Hz differs from target")
    peak, rise = float(fields["rx_during_peak_hz"]), float(fields["rx_during_above_baseline_db"])
    return dict(serial=fields["serial"], tx_off_verified=True, tx_lo_hz=float(fields["lo_hz"]),
                tx_readback_hz=readback, peak_hz=peak if math.isfinite(peak) else None,
                rise_db=rise if math.isfinite(rise) else None,
                internal_match=math.isfinite(rise) and rise >= 10 and abs(peak - target) <= 5_000,
                trigger_epoch=float(fields["tx_start_epoch"]))


def run_step(step, args, directory, interrupted, report):
    directory.mkdir()
    report["directory"] = str(directory)
    rx = step["receiver"] + ["--record-dir", str(directory)]
    tx = step["transmitter"]
    dump(directory / "commands.json", {"receiver": rx, "transmitter": tx})
    with (directory / "receiver.json").open("w") as output, (directory / "receiver.stderr").open("w") as errors:
        recorder = subprocess.Popen(rx, stdout=output, stderr=errors, start_new_session=True)
        try:
            deadline = time.monotonic() + 15
            while True:
                if interrupted:
                    raise InterruptedError("Stopped before transmission")
                if recorder.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("No live RTL baseline. Check receiver.stderr and receiver.json")
                partial = next(directory.glob("*.iq.partial"), None)
                if partial and partial.stat().st_size >= RATE * 4 * 8:
                    break
                time.sleep(0.05)
            # Keep the finite probe in its own process group. An interruption stops
            # subsequent steps, while the active probe completes its TX-off path.
            with (directory / "trigger.log").open("w") as trigger:
                if interrupted or recorder.poll() is not None:
                    raise InterruptedError("Stopped before transmission")
                result = subprocess.run(tx, stdout=trigger, stderr=subprocess.STDOUT, start_new_session=True)
            if result.returncode:
                raise RuntimeError("Probe failed. Check trigger.log before repeating the test")
            pluto = monitor((directory / "trigger.log").read_text(), step["target_hz"], args.pluto_serial)
            report.update(pluto=pluto, tx_off_verified=True)
            if recorder.wait(timeout=25):
                raise RuntimeError("RTL recording did not pass continuity or rate checks")
        finally:
            if recorder.poll() is None:
                recorder.terminate()
                try:
                    recorder.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    recorder.kill()
                    recorder.wait()
    capture = json.loads((directory / "receiver.json").read_text())
    if not capture["ok"] or capture["verified_recordings"] != 1:
        raise ValueError("Unverified RTL recording")
    paths = list(directory.glob("*.iq"))
    if len(paths) != 1:
        raise ValueError("Expected one RTL I/Q recording")
    trigger = datetime.fromtimestamp(pluto["trigger_epoch"], timezone.utc)
    external = verifier.verify(paths[0], step["target_hz"], trigger)
    if args.rtl_serial and external["device"] != "rtlsdr:" + args.rtl_serial:
        raise ValueError("Wrong RTL recording identity")
    report["rtl"] = external
    report["status"] = "pass" if external["matched"] else "inconclusive"
    if not external["matched"]:
        report["reason"] = "Independent RTL tone match incomplete"


def self_test():
    """Check planning, monitor evidence and process cleanup without opening a radio."""
    from contextlib import redirect_stderr
    from io import StringIO
    from unittest import TestCase
    from unittest.mock import patch

    check = TestCase()
    with patch.dict(os.environ, {"PLUTO_SERIAL": "p", "RTL_SERIAL": "r"}, clear=True):
        args, steps = arguments(["--frequency-hz", "325000000:0.20:-30:-20",
                                 "--frequency-hz", "430500000", "--repeat", "3", "--rtl-serial", "r2"])
        check.assertEqual(args.repeat, 3)
        check.assertEqual([s["duration_seconds"] for s in steps], [0.2, 0.1])
        check.assertEqual(steps[0]["receiver"][-2:], ["--rtl-serial", "r2"])
        check.assertEqual(steps[0]["transmitter"][-2:], ["--serial", "p"])
        check.assertIn("430500000.0", steps[1]["transmitter"])
        for invalid in ([], ["--run"], ["--frequency-hz", "nan"], ["--frequency-hz", "325000000:5"],
                        ["--frequency-hz", "325000000", "--repeat", "0"],
                        ["--frequency-hz", "325000000", "--frequency-hz", "100::invalid"]):
            with redirect_stderr(StringIO()), check.assertRaises(SystemExit):
                arguments(invalid)
    output = """action=burst setup=antenna serial=p lo_hz=325131072
tx_target_hz=325000000 rx_monitor_hz=325000000 tx_readback_tone_hz=325000001
tx_start_epoch=1700000000 rx_during_peak_hz=325000000 rx_during_above_baseline_db=21
TX software shutdown completed: burstComplete"""
    check.assertTrue(monitor(output, 325000000, "p")["internal_match"])
    for invalid in ("serial=p", "burstComplete", "325000001", "rx_monitor_hz=325000000"):
        with check.assertRaises((ValueError, KeyError)):
            monitor(output.replace(invalid, "invalid"), 325000000, "p")
    with tempfile.TemporaryDirectory() as tmp, patch.object(subprocess, "Popen") as popen, \
            patch.object(subprocess, "run") as probe:
        recorder = popen.return_value
        recorder.poll.return_value = None
        with check.assertRaises(InterruptedError):
            run_step(steps[0], args, Path(tmp) / "step-001", [signal.SIGINT], {})
        probe.assert_not_called()
        recorder.terminate.assert_called_once()
        recorder.wait.assert_called_once()
    return {**verifier.self_test(), "planner": True, "monitor": True, "cleanup": True}


def main():
    if sys.argv[1:] == ["--self-test"]:
        print(json.dumps(self_test(), indent=2, default=lambda value: value.item(), allow_nan=False))
        return 0
    args, steps = arguments(sys.argv[1:])
    if args.dry_run:
        print(json.dumps({"steps": steps, "repeat": args.repeat}, indent=2))
        return 0
    for exe in ("ChromaSDRStress", "ChromaSDRDuplexProbe"):
        if not os.access(args.bin_dir / exe, os.X_OK):
            sys.exit(f"Missing {exe}. Run swift build -c release or set --bin-dir")
    args.artifacts.mkdir(parents=True, exist_ok=True)
    directory = Path(tempfile.mkdtemp(prefix="ota-", dir=args.artifacts))
    print(f"Artifacts: {directory}", flush=True)
    interrupted = []
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda signum, _: interrupted.append(signum))
    run = {"status": "inconclusive", "planned": args.repeat * len(steps), "results": []}
    dump(directory / "result.json", run)
    for i in range(run["planned"]):
        if interrupted:
            break
        step = steps[i % len(steps)]
        report = dict(step=i+1, target_hz=step["target_hz"], status="fail", tx_off_verified=False)
        run["results"].append(report)
        print(f"Step {i+1}/{run['planned']} · {step['target_hz']} Hz", flush=True)
        try:
            run_step(step, args, directory / f"step-{i+1:03d}", interrupted, report)
        except (OSError, RuntimeError, ValueError, KeyError, OverflowError, subprocess.SubprocessError) as exc:
            report["reason"] = str(exc)
        dump(directory / "result.json", run)
        print(report["status"], report.get("reason", ""), flush=True)
        if report["status"] == "fail":
            break
    if any(item["status"] == "fail" for item in run["results"]):
        run["status"] = "fail"
    elif not interrupted and all(item["status"] == "pass" for item in run["results"]):
        run["status"] = "pass"
    dump(directory / "result.json", run)
    return 128 + interrupted[0] if interrupted else {"pass": 0, "fail": 1, "inconclusive": 2}[run["status"]]


if __name__ == "__main__":
    sys.exit(main())
