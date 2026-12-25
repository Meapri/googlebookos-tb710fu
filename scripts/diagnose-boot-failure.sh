#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Bounded host-side ADB probes, including when Android services stop responding.
set -euo pipefail
umask 077
exec python3 -I -B - "$0" "$@" <<'PYTHON'
import argparse
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys

SCRIPT = Path(sys.argv[1]).resolve()
ARTIFACTS = SCRIPT.parents[1] / "artifacts/boot-triage"
FLOOD = 10
BOOT_GRACE = 180


def options():
    parser = argparse.ArgumentParser(
        prog=SCRIPT.name, allow_abbrev=False,
        description="Read-only TB710FU boot triage over authorized ADB. Set ADB to override the executable.",
        epilog="Writes a private artifacts/boot-triage/<UTC timestamp>/ bundle. "
               "Exit 0: no fault detected, 2: findings or incomplete evidence, 1: capture failed.")
    parser.add_argument("-s", "--serial", required=True, help="ADB serial from adb devices")
    parser.add_argument("--fix-user", action="store_true",
                        help="only for a confirmed TB710FU stuck on user 0: switch to the existing main user")
    args = parser.parse_args(sys.argv[2:])
    if not re.fullmatch(r"[A-Za-z0-9_.:\[\]%-]{1,255}", args.serial):
        parser.error("invalid ADB serial")
    return args


class Capture:
    def __init__(self, args):
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S.%fZ")
        self.directory = ARTIFACTS / stamp
        self.raw = self.directory / "raw"
        self.raw.mkdir(parents=True)
        self.adb = [os.environ.get("ADB", "adb"), "-s", args.serial]
        self.status = {}
        self.data = {}
        self.evidence = []

    def save(self, path, text):
        # Logcat can still contain personal data. Keep the entire bundle private.
        text = text.replace(self.adb[2], "<serial>") if len(self.adb[2]) >= 5 else text
        text = re.sub(r"(?i)\b(?:[0-9a-f]{2}:){5}[0-9a-f]{2}\b", "<MAC>", text)
        path.write_text(text, encoding="utf-8")

    def run(self, name, *command, timeout=8):
        try:
            result = subprocess.run(self.adb + list(command), stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)
            out, err, rc = result.stdout, result.stderr, result.returncode
        except subprocess.TimeoutExpired as error:
            out, err, rc = error.stdout or b"", error.stderr or b"", 124
        text = out.decode("utf-8", "replace").replace("\r", "")
        error = err.decode("utf-8", "replace").replace("\r", "")
        # Android occasionally reports command failure on stdout with exit 0.
        if rc == 124 or "DUMP TIMEOUT" in text:
            status = "timeout"
        elif re.search(r"(?i)permission deni|operation not permitted|SecurityException", error + text[:120]):
            status = "denied"
        elif rc and "No such file" in error:
            status = "absent"
        elif rc:
            status = "error"
        else:
            status = "ok" if text.strip() else "empty"
        self.status[name] = status
        self.save(self.raw / (name + ".txt"), text)
        if error:
            self.save(self.raw / (name + ".err"), error)
        with (self.directory / "status.tsv").open("a", encoding="utf-8") as report:
            report.write(f"{name}\t{status}\t{rc}\t{len(out)}\n")
        # Keep partial logs for analysis, but never interpret a failed probe
        # as a valid scalar (particularly a user id).
        self.data[name] = text
        return text.strip() if status == "ok" else ""

    def prop(self, name):
        return self.run(name, "shell", "getprop", name)

    def finish(self, lines, code):
        summary = "\n".join(["TB710FU 부팅 진단 / Boot triage", *lines,
                             "비공개 로그 / Private logs — review before sharing.",
                             f"Bundle: {self.directory}"]) + "\n"
        self.save(self.directory / "evidence.txt", "\n".join(self.evidence))
        self.save(self.directory / "summary.txt", summary)
        print(summary, end="")
        return code


AVC = re.compile(r"\bavc:\s*denied\b", re.I)
PANIC = re.compile(r"kernel[ _-]*panic|panic - not syncing|Oops:|BUG: (?:soft|hard) lockup|"
                   r"(?:watchdog|wdog).*(?:bite\b(?! time)|bark\b(?! time)|lockup|timed out|expired|reset)|"
                   r"Unable to handle kernel (?:NULL|paging)", re.I)
FAULT = re.compile(r"\bfatal\b|SIG(?:ABRT|SEGV|BUS|ILL)|segfault|panic(?:ked)?\b|"
                   r"crash(?:ed|ing|loop)?\b|\bdied\b|am_proc_died|death of|received signal (?:[467]|11)\b|"
                   r"exited with (?:status [1-9]|signal)|"
                   r"\bANR\b|am_anr|not responding|timed? ?out|hang detected|aborted|"
                   r"failed (?:to |starting|initializing)|(?:init|startup|initialization|vm creation) failed|"
                   r"restarting|abort message", re.I)
DISPLAY = {"SurfaceFlinger": r"surfaceflinger", "HWC": r"\bhwc(?:2|3|hal)?\b|hwcomposer|(?:graphics|display)\.composer",
           "SystemUI": r"systemui|system_ui", "bootanim": r"bootanim"}
VM = {"Gunyah": r"gunyah|\bgh_(?:vm|rm|mem)", "crosvm": r"crosvm", "virglrenderer": r"virgl"}


def classify_logs(capture, reasons):
    data, evidence = capture.data, capture.evidence
    issues = []
    previous = []
    if re.search(r"panic|watchdog|wdog|hard[_-]?lockup", reasons, re.I):
        previous.append("bootreason")
        evidence.append("bootreason: " + reasons[:256])
    for source in ("pstore", "last_kmsg"):
        hit = next((line for line in data[source].splitlines() if PANIC.search(line)), None)
        if hit:
            previous.append(source)
            evidence.append(f"{source}: {hit[:512]}")
    if previous:
        issues.append("[KERNEL_PANIC/WATCHDOG] 이전 커널 장애 의심 / previous boot: " + ", ".join(previous))

    # Android may mirror a kernel audit record in logcat. Report the larger
    # sample rather than summing both. The threshold is a triage heuristic.
    samples = {key: [line for line in data[key].splitlines() if AVC.search(line)]
               for key in ("logcat", "dmesg")}
    source = max(samples, key=lambda key: len(samples[key]))
    denials = samples[source]
    if len(denials) >= FLOOD:
        topics = {"boot": r"boot|init|zygote|system_server", "input": r"input|touch|stylus|keyboard",
                  "bluetooth": r"bluetooth|bt_stack|bt_vendor", "gunyah": r"gunyah|gh_|crosvm"}
        counts = {name: sum(bool(re.search(pattern, line, re.I)) for line in denials)
                  for name, pattern in topics.items()}
        labels = " ".join(f"{name}={n}" for name, n in counts.items() if n)
        issues.append(f"[SELINUX_AVC_FLOOD] SELinux 거부 집중 / {len(denials)} avc: denied ({source}) {labels}")
        evidence.extend(f"{source}: {line[:512]}" for line in denials[:4])

    suspects = {}
    components = {**DISPLAY, **VM}
    for source in ("crash", "logcat", "dmesg"):
        for line in data[source].splitlines():
            if AVC.search(line):
                continue
            # Java and native crash records often name the process on a
            # separate line from FATAL EXCEPTION or Fatal signal.
            tombstone = source == "crash" and re.search(r"Process:|Cmdline:|>>>", line, re.I)
            if not tombstone and not FAULT.search(line):
                continue
            for name, pattern in components.items():
                if name not in suspects and re.search(pattern, line, re.I):
                    suspects[name] = source
                    evidence.append(f"{source}: {line[:512]}")
    return issues, suspects


def user_id(value):
    return int(value) if re.fullmatch(r"0|[1-9][0-9]{0,4}", value) and int(value) <= 21474 else None


def diagnose(args):
    c = Capture(args)
    if not shutil.which(c.adb[0]) or c.run("state", "get-state") != "device":
        return c.finish(["[ADB] 연결 실패 / Check adb devices -l, cable and USB authorization."], 1)
    model = c.prop("ro.product.vendor.device")
    vendor = c.prop("ro.vendor.build.fingerprint")
    known = model == "TB710FU" or vendor.startswith("Lenovo/TB710FU/")
    if not known and (model or vendor):
        return c.finish(["[ADB] 다른 기기 / Selected vendor device is not TB710FU. Check -s SERIAL."], 1)

    current = user_id(c.run("current-user", "shell", "am", "get-current-user"))
    main = user_id(c.run("main-user", "shell", "cmd", "user", "get-main-user"))
    headless = c.prop("ro.fw.mu.headless_system_user").lower()
    boot = c.prop("sys.boot_completed")
    complete = boot == "1"
    anim = c.prop("init.svc.bootanim")
    surface = c.prop("init.svc.surfaceflinger")
    reason = " ".join([c.prop("ro.boot.bootreason"), c.prop("sys.boot.reason")])
    uptime = c.run("uptime", "shell", "cat", "/proc/uptime").split()
    age = int(uptime[0].split(".")[0]) if uptime and re.fullmatch(r"\d{1,12}(?:\.\d+)?", uptime[0]) else None
    c.run("systemui", "shell", "pidof", "com.android.systemui")
    c.run("surfaceflinger", "shell", "dumpsys", "-t", "3", "SurfaceFlinger", "--latency")
    c.run("crash", "logcat", "-b", "crash", "-d", "-t", "1000", timeout=15)
    c.run("logcat", "logcat", "-b", "all", "-d", "-t", "6000", timeout=20)
    c.run("dmesg", "shell", "dmesg")
    c.run("pstore-list", "shell", "ls", "/sys/fs/pstore")
    c.run("pstore", "shell", "cat", "/sys/fs/pstore/console-*", "/sys/fs/pstore/dmesg-*")
    c.run("last_kmsg", "shell", "cat", "/proc/last_kmsg")

    issues, suspects = classify_logs(c, reason)
    if current == 0 and main is not None and main >= 10 and headless not in ("false", "0"):
        issues.insert(0, f"[HEADLESS_SYSTEM_USER] 시스템 사용자 0 / user 0 active, main user {main}")
        switch = ["shell", "am", "switch-user", str(main)]
        issues.insert(1, "  " + shlex.join(c.adb + switch))
        if args.fix_user:
            # Recheck immediately before the only mutating command. A normal
            # first boot may have selected its main user during log collection.
            if (not known or c.run("recheck-main", "shell", "cmd", "user", "get-main-user") != str(main)
                    or c.run("recheck-current", "shell", "am", "get-current-user") != "0"):
                outcome = "skipped: device or foreground/main user not confirmed"
            else:
                c.run("switch", *switch)
                if c.status["switch"] not in ("ok", "empty"):
                    outcome = "switch failed or timed out; check raw/switch.txt and status.tsv"
                elif c.run("after-switch", "shell", "am", "get-current-user") == str(main):
                    outcome = "foreground switch verified; unlock normally"
                else:
                    outcome = "switch requested, foreground change not yet verified"
            issues.insert(2, "  --fix-user: " + outcome)
    elif current is None or main is None or (current == 0 and main != 0):
        issues.append("[USER_UNKNOWN] 사용자 상태 불명 / check current-user and main-user probes")

    late = complete or (age is not None and age >= BOOT_GRACE)
    if (surface in ("restarting", "stopping") or c.status["surfaceflinger"] == "timeout"
            or (late and (surface == "stopped" or "Can't find service" in c.data["surfaceflinger"]))):
        suspects["SurfaceFlinger"] = "service"
    if complete and c.status["systemui"] == "error" and not c.data["systemui"].strip():
        suspects["SystemUI"] = "pidof"
    if anim == "restarting" or (late and anim == "running"):
        suspects["bootanim"] = "service"
    for group, label in ((DISPLAY, "[DISPLAY] 화면 정지·반복 종료 의심 / hang or crash"),
                         (VM, "[VM_FATAL] 가상화 오류 의심 / VM or renderer failure")):
        hits = [f"{key} ({suspects[key]})" for key in group if key in suspects]
        if hits:
            issues.append(label + ": " + ", ".join(hits))
    if not complete:
        issues.append("[BOOT_INCOMPLETE] 부팅 미완료 / sys.boot_completed != 1; recheck after startup")
    online = c.run("end-state", "get-state") == "device"
    if not known or c.status["logcat"] not in ("ok", "empty") or not online:
        issues.append("[INCOMPLETE] 수집 불완전 / check device identity, ADB and status.tsv")

    lines = [f"boot_completed={boot if boot in ('0','1') else '?'}  current={current}  main={main}  "
             f"uptime={age if age is not None else '?'}s"]
    lines += issues or ["[HEALTHY] 정상 부팅 / No boot failure detected in available logs."]
    unavailable = [key for key in ("dmesg", "pstore", "last_kmsg", "crash") if c.status[key] not in ("ok", "empty")]
    if unavailable:
        lines.append("일부 로그 제한 / Limited evidence: " + ", ".join(unavailable))
    return c.finish(lines, 2 if issues else 0)


try:
    sys.exit(diagnose(options()))
except (OSError, ValueError, KeyboardInterrupt) as error:
    sys.exit(f"Boot triage failed: {error or 'interrupted'}")
PYTHON
