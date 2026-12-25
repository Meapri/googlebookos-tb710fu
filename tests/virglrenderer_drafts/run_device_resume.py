#!/usr/bin/env python3
"""Optional hardware diagnostic for the owned rapid-resume cube.

Run only with an explicit adb serial and an already configured guest transport.
The transport must forward stdout and stdin without a pseudo-terminal. The
offline test runner never invokes adb or connects to a real guest.
"""
import argparse
from contextlib import nullcontext
from pathlib import Path
import json
import os
import re
import selectors
import signal
import subprocess
import sys
import time

PREFIX = "GB_OWNED_RAPID_"


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def power_cycle(serial, seconds, *, run=subprocess.run, delay=time.sleep):
    def adb(*args):
        return run(["adb", "-s", serial, "shell", *args], check=True,
                   timeout=8, capture_output=True, text=True).stdout

    def power():
        output = adb("dumpsys", "power")
        match = re.search(r"^\s*mWakefulness=(\w+)\s*$", output, re.M)
        require(match, "Android did not report mWakefulness")
        return match[1]

    def wait_power(*states):
        deadline = time.monotonic() + 12
        while True:
            state = power()
            if state in states:
                return state
            require(time.monotonic() < deadline, f"unexpected Android power state {state}")
            delay(0.25)

    require(power() == "Awake", "start with the selected tablet awake")
    try:
        adb("input", "keyevent", "KEYCODE_SLEEP")
        before = wait_power("Asleep", "Dozing")
        delay(seconds)
        after = power()
        require(after in ("Asleep", "Dozing"), "tablet woke before the hold completed")
    finally:
        # A failed dumpsys, disconnect or interruption must also attempt wake.
        adb("input", "keyevent", "KEYCODE_WAKEUP")
        wait_power("Awake")
    print("HOST_WAKE " + json.dumps(dict(start=before, end=after, wake="Awake",
                                         seconds=seconds, device_suspend_verified=False)), flush=True)


class Sequence:
    def __init__(self):
        self.requested = self.confirmed = self.pause_frame = self.samples = 0
        self.resumed = self.completed = self.started = False

    def consume(self, line):
        """Return True only for the first valid external pause after cycle 3."""
        if not line.startswith(PREFIX):
            return False
        event, payload = line[len(PREFIX):].split(":", 1)
        data = json.loads(payload)
        require(isinstance(data, dict) and not self.completed, "invalid or trailing cube record")
        if event == "LIMITS":
            require(not self.started and data.get("frame_limit") == 600 and
                    data.get("cycles") == 6 and data.get("alarm_seconds") == 240,
                    "unexpected rapid limits")
            self.started = True
            return False
        require(self.started, "missing rapid limits")
        if event == "REQUEST":
            n = data["request"]
            require(n == self.requested + 1 == self.confirmed + 1 and n <= 12 and
                    data["maximize"] is bool(n % 2) and (n <= 6 or self.resumed),
                    "out-of-order resize request")
            self.requested = n
        elif event == "CONFIRMED":
            n = data["request"]
            require(n == self.confirmed + 1 == self.requested and
                    data.get("old_swapchain_supplied") is True, "invalid resize confirmation")
            require(((data["width"], data["height"]) == (640, 480)) == (n % 2 == 0),
                    "wrong restored extent")
            self.confirmed = n
        elif event == "PAUSE":
            require(self.confirmed == self.requested == 6 and not self.pause_frame and
                    data.get("host_wake_required") is True and 0 < data["frame"] < 600,
                    "invalid or guest-only pause")
            self.pause_frame = data["frame"]
            return True
        elif event == "RESUME":
            require(self.pause_frame and data["frame"] == self.pause_frame and not self.resumed and
                    data.get("host_wake_ack") is True and 2000 <= data["elapsed_ms"] <= 180000,
                    "invalid wake acknowledgement")
            self.resumed = True
        elif event == "SAMPLE":
            require(self.resumed and self.samples < 2 and
                    data["after_resume"] == (1, 32)[self.samples], "missing post-wake presents")
            self.samples += 1
        elif event == "COMPLETED":
            require(self.resumed and self.samples == 2 and
                    self.requested == self.confirmed == data["requests"] == data["confirmed"] == 12 and
                    32 <= data["after_resume"] <= data["presents"] <= 600 and
                    data.get("presentation_verified") is False and
                    data.get("device_suspend_verified") is False, "incomplete rapid-resume record")
            self.completed = True
        else:
            require(event in ("CONFIGURE", "CREATE"), f"unexpected record {event}")
        return False


def run_guest(command, wake, *, timeout=270):
    sequence = Sequence()
    deadline = time.monotonic() + timeout
    process = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               start_new_session=True)
    try:
        pending = b""
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout, selectors.EVENT_READ)
            remaining = 512 * 1024
            while True:
                wait = deadline - time.monotonic()
                require(wait > 0 and selector.select(wait), "guest output deadline expired")
                block = os.read(process.stdout.fileno(), 8192)
                if not block:
                    break
                remaining -= len(block)
                require(remaining >= 0, "guest output exceeded 512 KiB")
                pending += block
                while b"\n" in pending:
                    item, pending = pending.split(b"\n", 1)
                    line = item.decode("utf-8", errors="replace").rstrip("\r")
                    print(line, flush=True)
                    if sequence.consume(line):
                        wake()
                        require(process.poll() is None, "guest exited during wake")
                        process.stdin.write(b"resume\n")
                        process.stdin.flush()
        require(not pending, "truncated final guest record")
        rc = process.wait(timeout=max(0.1, deadline - time.monotonic()))
        require(rc == 0 and sequence.completed, f"guest exit {rc} or missing completion")
    finally:
        if process.poll() is None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
        process.stdin.close()
        process.stdout.close()


def check_renderer_log(stream):
    # Read only this run, even if the caller keeps a VM log open for hours.
    # Cap the read and reject rotation/truncation, which could hide a failure.
    now = os.stat(stream.name)
    require(os.path.samestat(now, os.fstat(stream.fileno())) and now.st_size >= stream.tell(),
            "renderer log was rotated or truncated")
    data = stream.read(4 * 1024 * 1024 + 1)
    require(len(data) <= 4 * 1024 * 1024, "renderer log exceeded 4 MiB")
    require(b"GB-ANDROID-IMAGE" in data, "no new bridge evidence in renderer log")
    lost = False
    for line in data.splitlines():
        require(b"GB-ANDROID-IMAGE-REFUSED:" not in line, "renderer permanently refused a buffer")
        if b"GB-ANDROID-IMAGE-RECOVERY:" in line:
            require(b"unsupported_live_state" not in line, "renderer could not restore this state")
            if b"context_lost" in line:
                lost = True
            elif b"context_recreated" in line:
                lost = False
    require(not lost, "context loss without completed recreation")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serial", required=True, help="adb serial of the tablet to sleep and wake")
    parser.add_argument("--seconds", type=int, choices=(5, 30, 120), required=True)
    parser.add_argument("--renderer-log", type=Path,
                        help="optional live host log, already being captured before this run")
    parser.add_argument("command", nargs=argparse.REMAINDER,
                        help="-- followed by a guest transport launching vkcube in owned-stdin-v1 mode")
    args = parser.parse_args()
    if not args.serial.strip() or args.command[:1] != ["--"] or len(args.command) < 2:
        parser.error("supply a serial and -- followed by the guest command")
    try:
        if args.renderer_log:
            require(args.renderer_log.is_file(), "renderer log must be an existing regular file")
        with (args.renderer_log.open("rb") if args.renderer_log else nullcontext()) as log:
            if log:
                log.seek(0, os.SEEK_END)
            run_guest(args.command[1:], lambda: power_cycle(args.serial, args.seconds))
            if log:
                check_renderer_log(log)
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError) as error:
        print(f"Diagnostic failed: {error}", file=sys.stderr)
        return 2
    print("PASS controller (power-state observations and guest presents only)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
