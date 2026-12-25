#!/usr/bin/env python3
"""Offline validator for patches/tb710fu/opt/touch drafts (Python 3.9+ stdlib only)."""

import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

DIR = Path(__file__).resolve().parent

# Verified against nt36532_ts.ko disassembly (nvt_extra_proc_init + *_store).
NVT_PROC_RANGES = {
    "/proc/panel_direction": (0, 3),
    "/proc/report_threshold": (0, 3),
    "/proc/game_mode": (0, 5),
    "/proc/game_edge": (0, 3),
    "/proc/support_pen": (0, 3),
    "/proc/haptics": (0, 1),
    "/proc/pen_type": (0, 5),
    "/proc/pen_wakeup_mode": (0, 1),
}

# Verified against R2 /system/lib64/libinputflinger.so string table.
ALLOWED_IDC_KEYS = {
    "device.internal",
    "touch.deviceType",
    "touch.orientationAware",
    "touch.pressure.calibration",
    "touch.pressure.scale",
    "touch.size.calibration",
    "touch.size.scale",
    "touch.size.bias",
    "touch.size.isSummed",
}
ALLOWED_GESTURE_PROPS = {
    "Stationary_Wiggle_Filter_Enabled",
    "Finger_Moving_Energy",
    "Finger_Moving_Hysteresis",
    "Max_Stationary_Move_Speed",
    "Max_Stationary_Move_Speed_Hysteresis",
    "Max_Stationary_Move_Suppress_Distance",
    "Palm_Width",
    "Multiple_Palm_Width",
    "Palm_Pressure",
    "Pointer_Sensitivity",
    "Scroll_Sensitivity",
}
VALID_SF_DURATIONS = {
    "debug.sf.late.app.duration",
    "debug.sf.early.app.duration",
    "debug.sf.earlyGl.app.duration",
    "debug.sf.late.sf.duration",
    "debug.sf.early.sf.duration",
    "debug.sf.earlyGl.sf.duration",
}


def fail(msg):
    raise SystemExit(f"VALIDATION FAILED: {msg}")


def check_rc(path):
    text = path.read_text(encoding="ascii")
    sf_vals = {}
    writes = {}
    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#") or line.startswith("on "):
            continue
        parts = line.split()
        cmd = parts[0]
        if cmd == "write" and len(parts) == 3:
            target, val = parts[1], parts[2]
            if target not in NVT_PROC_RANGES:
                fail(f"{path.name}:{lineno}: unexpected proc write target {target}")
            lo, hi = NVT_PROC_RANGES[target]
            try:
                ival = int(val, 10)
            except ValueError:
                fail(f"{path.name}:{lineno}: non-integer proc value {val!r}")
            if not (lo <= ival <= hi):
                fail(f"{path.name}:{lineno}: {target}={ival} outside driver range [{lo}, {hi}]")
            writes[target] = ival
        elif cmd == "setprop" and len(parts) == 3:
            key, val = parts[1], parts[2]
            if key in VALID_SF_DURATIONS:
                ns = int(val, 10)
                if not (1_000_000 <= ns <= 10_000_000):
                    fail(f"{path.name}:{lineno}: {key}={ns}ns outside 144Hz-safe range [1ms, 10ms]")
                sf_vals[key] = ns
            elif key == "debug.sf.enable_gl_backpressure":
                if val not in ("0", "1"):
                    fail(f"{path.name}:{lineno}: invalid {key}={val}")
            else:
                fail(f"{path.name}:{lineno}: unexpected setprop key {key}")
        elif cmd == "chmod" and len(parts) == 3:
            mode, target = parts[1], parts[2]
            if not re.fullmatch(r"0[0-7]{3}", mode) or target not in NVT_PROC_RANGES:
                fail(f"{path.name}:{lineno}: invalid chmod {line!r}")
        else:
            fail(f"{path.name}:{lineno}: unsupported rc command {line!r}")

    if set(sf_vals) != VALID_SF_DURATIONS:
        fail(f"{path.name}: missing SF duration keys: {sorted(VALID_SF_DURATIONS - set(sf_vals))}")
    if sf_vals["debug.sf.late.app.duration"] + sf_vals["debug.sf.late.sf.duration"] >= 16_000_000:
        fail(f"{path.name}: late app+sf duration still >= 16ms")
    if writes.get("/proc/panel_direction") != 3:
        fail(f"{path.name}: expected /proc/panel_direction = 3 for ORIENTATION_270")
    print(f"OK {path.name}: {len(sf_vals)} SF durations, writes={writes}")


def check_idc(path, allow_gesture=False):
    text = path.read_text(encoding="ascii")
    seen = set()
    for lineno, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        m = re.fullmatch(r"([A-Za-z0-9._-]+)\s*=\s*([A-Za-z0-9._-]+)", line)
        if not m:
            fail(f"{path.name}:{lineno}: invalid IDC syntax: {line!r}")
        key, val = m.group(1), m.group(2)
        if key in seen:
            fail(f"{path.name}:{lineno}: duplicate IDC key {key}")
        seen.add(key)
        if key.startswith("gestureProp."):
            if not allow_gesture:
                fail(f"{path.name}:{lineno}: gestureProp not expected in touchscreen IDC")
            gkey = key.split(".", 1)[1]
            if gkey not in ALLOWED_GESTURE_PROPS:
                fail(f"{path.name}:{lineno}: unverified gestureProp {gkey}")
        elif key not in ALLOWED_IDC_KEYS:
            fail(f"{path.name}:{lineno}: unverified IDC key {key}")
        if key == "touch.size.calibration" and val not in ("none", "geometric", "diameter", "box", "area"):
            fail(f"{path.name}:{lineno}: invalid touch.size.calibration {val}")
        if key == "touch.pressure.calibration" and val not in ("none", "physical", "amplitude"):
            fail(f"{path.name}:{lineno}: invalid touch.pressure.calibration {val}")
    if not seen:
        fail(f"{path.name}: no active IDC entries found")
    print(f"OK {path.name}: {len(seen)} verified IDC keys")


def check_patch_syntax(path):
    raw = path.read_text(encoding="utf-8")
    if not (raw.startswith("--- a/") and "\n+++ b/" in raw and "\n@@ " in raw):
        fail(f"{path.name}: invalid unified diff header")
    print(f"OK {path.name}: unified diff header/hunks well-formed")


def check_patch_apply(patch_path, target_rel, r2_root):
    src = r2_root / target_rel
    if not src.is_file():
        fail(f"--r2-root missing {target_rel}")
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        dst = tmp / target_rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(tmp.parent))
        data = patch_path.read_bytes()
        cmd = ("git", "apply", "--no-index", "--whitespace=error", f"--include={target_rel}")
        subprocess.run((*cmd, "--check", "-"), input=data, cwd=tmp, env=env, check=True)
        subprocess.run((*cmd, "-"), input=data, cwd=tmp, env=env, check=True)
        subprocess.run((*cmd, "-R", "--check", "-"), input=data, cwd=tmp, env=env, check=True)
    print(f"OK {patch_path.name}: clean forward + reverse git apply on {target_rel}")


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--r2-root", type=Path, help="optional extracted R2 root containing vendor/build.prop and system/build.prop")
    args = p.parse_args()

    check_rc(DIR / "init-tb710fu-touch.rc")
    check_idc(DIR / "idc/NVTCapacitiveTouchScreen.idc", allow_gesture=False)
    check_idc(DIR / "idc/Lenovo_Keyboard_Pack_For_Yoga_Tab_Touchpad.idc", allow_gesture=True)
    check_patch_syntax(DIR / "vendor-sf-144hz.patch")
    check_patch_syntax(DIR / "system-blur-hwui.patch")

    if args.r2_root:
        check_patch_apply(DIR / "vendor-sf-144hz.patch", "vendor/build.prop", args.r2_root)
        check_patch_apply(DIR / "system-blur-hwui.patch", "system/build.prop", args.r2_root)

    print("ALL TOUCH TUNING CHECKS PASSED")


if __name__ == "__main__":
    main()
