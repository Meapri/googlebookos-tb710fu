"""No device access. Drive both sides of the optional host wake handshake."""
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import subprocess
import sys
import unittest
import tempfile

import run_device_resume as device


def fake_guest(case):
    def send(event, **data):
        print(device.PREFIX + event + ":" + json.dumps(data), flush=True)

    send("LIMITS", frame_limit=600, cycles=6, alarm_seconds=240)
    for i in range(1, 13):
        send("REQUEST", request=i, maximize=bool(i % 2))
        send("CONFIRMED", request=i, old_swapchain_supplied=True,
             width=1280 if i % 2 else 640, height=688 if i % 2 else 480)
        if i == 6:
            send("PAUSE", frame=64, host_wake_required=case != "guest_only")
            if sys.stdin.readline() != "resume\n":
                return 2
            if case == "duplicate":
                send("PAUSE", frame=64, host_wake_required=True)
            send("RESUME", frame=64, host_wake_ack=True, elapsed_ms=5000)
            send("SAMPLE", after_resume=1)
            if case != "missing_sample":
                send("SAMPLE", after_resume=32)
    send("COMPLETED", requests=12, confirmed=12, after_resume=536, presents=600,
         presentation_verified=False, device_suspend_verified=False)
    return 3 if case == "early_exit" else 0


class ControllerTests(unittest.TestCase):
    def test_transport(self):
        for case in ["normal", "guest_only", "duplicate", "missing_sample", "early_exit"]:
            with self.subTest(case=case), redirect_stdout(StringIO()):
                wakes = []
                cmd = [sys.executable, "-B", str(Path(__file__).resolve()), case]
                if case == "normal":
                    device.run_guest(cmd, lambda: wakes.append(True), timeout=10)
                else:
                    with self.assertRaises(ValueError):
                        device.run_guest(cmd, lambda: wakes.append(True), timeout=10)
                self.assertEqual(len(wakes), int(case != "guest_only"))

    def test_renderer_evidence(self):
        with tempfile.NamedTemporaryFile() as log:
            def check(data):
                log.seek(0)
                log.truncate()
                log.write(b"GB-ANDROID-IMAGE-REFUSED: earlier run\n")
                start = log.tell()
                log.write(data)
                log.seek(start)
                device.check_renderer_log(log)

            check(b"GB-ANDROID-IMAGE: ok\n")
            lost = b"GB-ANDROID-IMAGE-RECOVERY: context_lost\n"
            check(lost + b"GB-ANDROID-IMAGE-RECOVERY: context_recreated\n")
            for failure in (lost, b"", b"GB-ANDROID-IMAGE-REFUSED: permanent_refusal\n",
                            b"GB-ANDROID-IMAGE-RECOVERY: unsupported_live_state\n"):
                with self.assertRaises(ValueError):
                    check(failure)

    def test_power_and_failure_cleanup(self):
        for failure in ("none", "hold", "dumpsys", "already_sleeping"):
            with self.subTest(failure=failure), redirect_stdout(StringIO()):
                events = []
                states = iter(["Asleep" if failure == "already_sleeping" else "Awake",
                               "Dozing", "Awake" if failure == "hold" else "Asleep", "Awake"])

                def adb(cmd, **kwargs):
                    self.assertEqual(cmd[:4], ["adb", "-s", "MOCK", "shell"])
                    if cmd[4] == "input":
                        events.append(cmd[6])
                        return subprocess.CompletedProcess(cmd, 0, "")
                    self.assertEqual(cmd[4:], ["dumpsys", "power"])
                    state = next(states)
                    if failure == "dumpsys" and state == "Asleep":
                        raise OSError("simulated disconnect")
                    return subprocess.CompletedProcess(cmd, 0, f"  mWakefulness={state}\n")

                def cycle():
                    device.power_cycle("MOCK", 5, run=adb, delay=lambda n: self.assertEqual(n, 5))

                if failure == "none":
                    cycle()
                else:
                    with self.assertRaises((OSError, ValueError)):
                        cycle()
                self.assertEqual(events, [] if failure == "already_sleeping" else
                                 ["KEYCODE_SLEEP", "KEYCODE_WAKEUP"])


if __name__ == "__main__":
    if len(sys.argv) == 2:
        sys.exit(fake_guest(sys.argv[1]))
    unittest.main()
