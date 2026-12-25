#!/usr/bin/env python3
"""Offline verification test suite for Korean 17ef:6271 KL candidates."""

from __future__ import annotations

import argparse
import hashlib
import os
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[3]
PERIPHERALS_RENDER = REPO_ROOT / "patches/tb710fu/peripherals/render.py"
PERIPHERALS_INC = REPO_ROOT / "patches/tb710fu/peripherals/input/keyboard.kl.inc"

sys.path.insert(0, str(HERE))
import render_korean_kl as rk  # noqa: E402


# Standard scan codes and HID usages that must stay intact on 17ef:6271.
REQUIRED_SCANS = {
    1: "ESCAPE",
    15: "TAB",
    29: "CTRL_LEFT",
    42: "SHIFT_LEFT",
    54: "SHIFT_RIGHT",
    56: "ALT_LEFT",
    57: "SPACE",
    58: "CAPS_LOCK",
    97: "CTRL_RIGHT",
    99: "SYSRQ",
    100: "ALT_RIGHT",
    113: "VOLUME_MUTE",
    114: "VOLUME_DOWN",
    115: "VOLUME_UP",
    122: "KANA",
    123: "EISU",
    125: "META_LEFT",
    126: "META_RIGHT",
    152: "LOCK",
    158: "BACK",
    163: "MEDIA_NEXT",
    164: "MEDIA_PLAY_PAUSE",
    165: "MEDIA_PREVIOUS",
    166: "MEDIA_STOP",
    224: "BRIGHTNESS_DOWN",
    225: "BRIGHTNESS_UP",
    248: "MUTE",
    368: "LANGUAGE_SWITCH",
    372: "FULLSCREEN",
}

REQUIRED_FALLBACK_USAGES = {
    0x0C0065: "SCREENSHOT",
    0x0C006F: "BRIGHTNESS_UP",
    0x0C0070: "BRIGHTNESS_DOWN",
    0x0C01A2: "ALL_APPS",
    0x0C029D: "LANGUAGE_SWITCH",
}

FORBIDDEN_ZUI_LABELS = {
    "SCREEN_LOCK",
    "FULL_SCREEN",
    "TP_MUTE",
    "SPLIT_SCREEN",
    "SUPER_CONNECT",
    "LENOVO_VOLUME_MUTE",
    "KEYBOARD_RESTORE",
    "KEYBOARD_REVERSE",
}

PATCHES = {
    "hangul": HERE / "hangul-122.patch",
    "hangul-and-alt-right": HERE / "hangul-122-and-alt-right-100.patch",
}


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def build_synthetic_generic() -> bytes:
    # Build a synthetic layout matching R2 line numbering around lines 119-148
    # so both render_korean_kl and git apply --no-index can be tested offline.
    lines = ["# synthetic test vector"] * 118
    lines.extend([
        "key 97    CTRL_RIGHT",
        "key 98    NUMPAD_DIVIDE",
        "key 99    SYSRQ",
        "key 100   ALT_RIGHT",
        '# key 101 "KEY_LINEFEED"',
        "key 102   MOVE_HOME",
        "key 103   DPAD_UP",
        "key 104   PAGE_UP",
        "key 105   DPAD_LEFT",
        "key 106   DPAD_RIGHT",
        "key 107   MOVE_END",
        "key 108   DPAD_DOWN",
        "key 109   PAGE_DOWN",
        "key 110   INSERT",
        "key 111   FORWARD_DEL",
        '# key 112 "KEY_MACRO"',
        "key 113   VOLUME_MUTE",
        "key 114   VOLUME_DOWN",
        "key 115   VOLUME_UP",
        "key 116   POWER",
        "key 117   NUMPAD_EQUALS",
        '# key 118 "KEY_KPPLUSMINUS"',
        "key 119   BREAK",
        "key 120   RECENT_APPS",
        "key 121   NUMPAD_COMMA",
        "key 122   KANA",
        "key 123   EISU",
        "key 124   YEN",
        "key 125   META_LEFT",
        "key 126   META_RIGHT",
    ])
    present = {97, 98, 99, 100, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111,
               113, 114, 115, 116, 117, 119, 120, 121, 122, 123, 124, 125, 126}
    for code, label in sorted(REQUIRED_SCANS.items()):
        if code not in present:
            lines.append(f"key {code}   {label}")
    for usage, label in sorted(REQUIRED_FALLBACK_USAGES.items()):
        lines.append(f"key usage {usage:#x} {label} FALLBACK_USAGE_MAPPING")
    return ("\n".join(lines) + "\n").encode("ascii")


def verify_rules(data: bytes, variant: str) -> None:
    rules = rk.parse_kl(data)
    labels = {label for _, (label, _) in rules.items()}
    bad = labels & FORBIDDEN_ZUI_LABELS
    if bad:
        raise AssertionError(f"{variant}: forbidden non-R2 labels present: {sorted(bad)}")

    for code, default_label in REQUIRED_SCANS.items():
        if code == 122:
            expected = "LANGUAGE_SWITCH"
        elif code == 100 and variant == "hangul-and-alt-right":
            expected = "LANGUAGE_SWITCH"
        else:
            expected = default_label
        actual = rules.get(("key", code))
        if actual != (expected, None):
            raise AssertionError(f"{variant}: scan {code} expected ({expected}, None), got {actual}")

    for usage, label in REQUIRED_FALLBACK_USAGES.items():
        actual = rules.get(("usage", usage))
        if actual != (label, "FALLBACK_USAGE_MAPPING"):
            raise AssertionError(f"{variant}: fallback usage {usage:#x} changed: {actual}")

    for usage, label in rk.CUSTOM_USAGES.items():
        actual = rules.get(("usage", usage))
        if actual != (label, None):
            raise AssertionError(f"{variant}: custom usage {usage:#x} expected ({label}, None), got {actual}")


def apply_git_patch(base_bytes: bytes, patch_path: Path) -> bytes:
    patch_bytes = patch_path.read_bytes()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        target = root / rk.TARGET_REL
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(base_bytes)
        env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(root.parent))
        cmd = ("git", "apply", "--no-index", "--whitespace=error", f"--include={rk.TARGET_REL}")
        subprocess.run((*cmd, "--check", "-"), input=patch_bytes, cwd=root, env=env, check=True)
        subprocess.run((*cmd, "-"), input=patch_bytes, cwd=root, env=env, check=True)
        patched = target.read_bytes()
        # Reverse-apply check guarantees clean round-trip.
        subprocess.run((*cmd, "-R", "--check", "-"), input=patch_bytes, cwd=root, env=env, check=True)
        subprocess.run((*cmd, "-R", "-"), input=patch_bytes, cwd=root, env=env, check=True)
        if target.read_bytes() != base_bytes:
            raise AssertionError(f"reverse apply did not restore exact base for {patch_path.name}")
        return patched


def verify_invalid_inputs_rejected(base_generic: bytes, fragment: bytes) -> int:
    cases = [
        ("unknown digest", lambda: rk.render_from_r2_source(base_generic + b"\n", "hangul")),
        ("unknown variant", lambda: rk.apply_korean_variant(base_generic, "invalid", fragment)),
        ("CRLF line ending", lambda: rk.parse_kl(b"key 122 LANGUAGE_SWITCH\r\n")),
        ("non-ASCII byte", lambda: rk.parse_kl("key 122 한영\n".encode("utf-8"))),
        ("duplicate scan 122", lambda: rk.parse_kl(b"key 122 LANGUAGE_SWITCH\nkey 0x7a KANA\n")),
        ("duplicate usage", lambda: rk.parse_kl(b"key usage 0x0c038e LOCK\nkey usage 0x0c038e LOCK\n")),
        ("missing custom usage", lambda: rk.apply_korean_variant(base_generic, "hangul", None)),
    ]
    for label, fn in cases:
        try:
            fn()
        except ValueError:
            continue
        raise AssertionError(f"invalid input was not rejected: {label}")
    return len(cases)


def run_suite(generic_path: Path | None) -> None:
    fragment = PERIPHERALS_INC.read_bytes()
    if generic_path is not None:
        generic = generic_path.read_bytes()
        if sha256(generic) != rk.R2_GENERIC_SHA256:
            raise AssertionError("supplied Generic.kl does not match pinned R2 SHA-256")
        base_6271 = generic + b"\n" + fragment
        if sha256(base_6271) != rk.R2_BASE_6271_SHA256:
            raise AssertionError("base Vendor_17ef_Product_6271.kl digest mismatch")
        basis = "R2 Generic.kl (SHA-256 verified)"
    else:
        generic = build_synthetic_generic()
        base_6271 = generic + b"\n" + fragment
        basis = "built-in synthetic test vector (pass --generic PATH for full R2 check)"

    with tempfile.TemporaryDirectory() as tmp:
        for variant, patch_path in PATCHES.items():
            patched = apply_git_patch(base_6271, patch_path)
            if generic_path is not None:
                from_generic = rk.render_from_r2_source(generic, variant)
                from_base = rk.render_from_r2_source(base_6271, variant)
                if from_generic != from_base or from_generic != patched:
                    raise AssertionError(f"{variant}: patch and renderer outputs differ")
                if sha256(patched) != rk.EXPECTED_OUTPUT_SHA256[variant]:
                    raise AssertionError(f"{variant}: output SHA-256 mismatch")
                if variant == "hangul":
                    ref = subprocess.check_output(
                        [sys.executable, "-IB", str(PERIPHERALS_RENDER), "keyboard", "--hangul", str(generic_path)]
                    )
                    if ref != patched:
                        raise AssertionError("hangul variant differs from peripherals/render.py keyboard --hangul")
            else:
                rendered = rk.apply_korean_variant(generic, variant, fragment)
                if rendered != patched:
                    raise AssertionError(f"{variant}: synthetic patch and renderer outputs differ")

            verify_rules(patched, variant)
            staged = rk.stage_file(Path(tmp) / variant, patched)
            if stat.S_IMODE(staged.stat().st_mode) != 0o644:
                raise AssertionError(f"{variant}: staged mode is not 0644")

    rejected = verify_invalid_inputs_rejected(generic, fragment)
    print(
        f"PASS: {basis}; verified 2 patches (forward+reverse git apply), "
        f"renderer parity, 0644 staging, {rejected} invalid cases rejected"
    )


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--generic", type=Path, help="Optional path to unmodified R2 Generic.kl")
    args = parser.parse_args(argv)
    run_suite(args.generic)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
