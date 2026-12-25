#!/usr/bin/env python3
"""Render a Korean Vendor_17ef_Product_6271.kl candidate for Googlebook OS R2.

Variants:
  hangul (safe default):
    Maps scan 122 (KEY_HANGEUL, lenovo_keyboard.ko hid_to_sc[0x90]) from KANA
    to LANGUAGE_SWITCH while preserving scan 100 as ALT_RIGHT (compatible with
    Gboard's native enable_right_alt_key_toggle_korean_english=true toggle).
    Byte-for-byte identical to patches/tb710fu/peripherals/render.py keyboard --hangul.

  hangul-and-alt-right (optional KR ALT_RIGHT override):
    Maps BOTH scan 100 (KEY_RIGHTALT) AND scan 122 (KEY_HANGEUL) to
    LANGUAGE_SWITCH. Use only if the physical 한/영 key emits scan 100 and
    system-wide LANGUAGE_SWITCH is preferred over Gboard's Right-Alt setting.
    Trade-off: physical Right Alt can no longer act as an ALT_RIGHT modifier.
"""

from __future__ import annotations

import argparse
import hashlib
import os
import re
import stat
import sys
from pathlib import Path


HERE = Path(__file__).resolve().parent
PERIPHERALS_INPUT = HERE.parents[1] / "peripherals/input/keyboard.kl.inc"
TARGET_REL = Path("system/usr/keylayout/Vendor_17ef_Product_6271.kl")

R2_GENERIC_SHA256 = "e5c3ab4a86e74e3b63a481117b5839f33d153da78bda5022f54a79f4507ccde3"
R2_BASE_6271_SHA256 = "10fbbed0b1c59519ade4ac07effa623abd45ca1c7d5f293be0576e26e1010e2d"

EXPECTED_OUTPUT_SHA256 = {
    "hangul": "8211ae48b55f814291e7b34e2f83158e9097aacd62f7b3d1420145ed14886371",
    "hangul-and-alt-right": "664477c8fec06588ba6060139ce875440c1b4d4728573ad6bc5b7d1812171a46",
}

CUSTOM_USAGES = {
    0x0C038E: "LOCK",
    0x0C0391: "MUTE",
    0x0C0394: "FULLSCREEN",
}


def iter_kl_lines(data: bytes):
    if not data.endswith(b"\n") or re.search(rb"[^\t\n -~]", data):
        raise ValueError("expected ASCII KL with LF line endings and a final newline")
    for number, line in enumerate(data.decode("ascii").split("\n"), 1):
        line = line.strip()
        if line and not line.startswith("#"):
            yield number, line


def parse_kl(data: bytes) -> dict:
    rules = {}
    for number, line in iter_kl_lines(data):
        match = re.fullmatch(
            r"(key(?:\s+usage)?|axis|led|sensor)\s+(0x[0-9a-fA-F]+|0|[1-9][0-9]*)"
            r"\s+([A-Z0-9_]+)(?:\s+([A-Z_]+))?",
            line,
        )
        if not match:
            raise ValueError(f"invalid KL declaration at line {number}: {line}")
        kind, code, label, qualifier = match.groups()
        kind = kind.split()[-1]
        key = (kind, int(code, 0))
        if key in rules:
            raise ValueError(f"duplicate {kind} {code} at line {number}")
        rules[key] = (label, qualifier)
    return rules


def apply_korean_variant(source: bytes, variant: str, fragment: bytes | None = None) -> bytes:
    """Transform a base KL (R2 Generic.kl + fragment, or base 6271.kl) into a Korean variant."""
    if variant not in EXPECTED_OUTPUT_SHA256:
        raise ValueError(f"unknown variant: {variant}")

    base = source + b"\n" + fragment if fragment is not None else source
    expected = parse_kl(base)
    labels = {label for (kind, _), (label, _) in expected.items() if kind in ("key", "usage")}

    if "LANGUAGE_SWITCH" not in labels:
        raise ValueError("base layout does not define LANGUAGE_SWITCH")
    for usage, label in CUSTOM_USAGES.items():
        if expected.get(("usage", usage)) != (label, None):
            raise ValueError(f"missing verified 17ef:6271 usage {usage:#x} -> {label}")
    if expected.get(("key", 122)) != ("KANA", None):
        raise ValueError("expected scan 122 -> KANA in base layout")

    if base.count(b"key 122   KANA\n") != 1:
        raise ValueError("expected exactly one 'key 122   KANA' line")
    rendered = base.replace(b"key 122   KANA\n", b"key 122   LANGUAGE_SWITCH\n", 1)
    expected[("key", 122)] = ("LANGUAGE_SWITCH", None)

    if variant == "hangul-and-alt-right":
        if expected.get(("key", 100)) != ("ALT_RIGHT", None):
            raise ValueError("expected scan 100 -> ALT_RIGHT in base layout")
        if rendered.count(b"key 100   ALT_RIGHT\n") != 1:
            raise ValueError("expected exactly one 'key 100   ALT_RIGHT' line")
        rendered = rendered.replace(b"key 100   ALT_RIGHT\n", b"key 100   LANGUAGE_SWITCH\n", 1)
        expected[("key", 100)] = ("LANGUAGE_SWITCH", None)

    if parse_kl(rendered) != expected:
        raise ValueError(f"{variant}: rendered KL map mismatch")
    return rendered


def render_from_r2_source(source: bytes, variant: str) -> bytes:
    digest = hashlib.sha256(source).hexdigest()
    if digest == R2_GENERIC_SHA256:
        fragment = PERIPHERALS_INPUT.read_bytes()
        rendered = apply_korean_variant(source, variant, fragment=fragment)
    elif digest == R2_BASE_6271_SHA256:
        rendered = apply_korean_variant(source, variant, fragment=None)
    else:
        raise ValueError(
            "expected unmodified R2 Generic.kl "
            f"({R2_GENERIC_SHA256}) or base Vendor_17ef_Product_6271.kl "
            f"({R2_BASE_6271_SHA256}), got {digest}"
        )

    out_sha = hashlib.sha256(rendered).hexdigest()
    if out_sha != EXPECTED_OUTPUT_SHA256[variant]:
        raise ValueError(
            f"output digest mismatch for {variant}: expected {EXPECTED_OUTPUT_SHA256[variant]}, got {out_sha}"
        )
    return rendered


def stage_file(out_dir: Path, data: bytes) -> Path:
    root = out_dir.resolve()
    if root == Path(root.anchor):
        raise ValueError("expected a local staging directory")
    target = root / TARGET_REL
    if target.resolve() != target:
        raise ValueError(f"symlink in staging path: {target}")
    target.parent.mkdir(parents=True, exist_ok=True)
    handle = target.open("xb")
    try:
        with handle:
            handle.write(data)
            os.fchmod(handle.fileno(), 0o644)
        if stat.S_IMODE(target.stat().st_mode) != 0o644 or target.read_bytes() != data:
            raise ValueError(f"staged file verification failed: {target}")
    except (OSError, ValueError):
        target.unlink(missing_ok=True)
        raise
    return target


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument(
        "source",
        type=Path,
        help="Path to unmodified R2 Generic.kl or base rendered Vendor_17ef_Product_6271.kl",
    )
    parser.add_argument(
        "--variant",
        choices=("hangul", "hangul-and-alt-right"),
        default="hangul",
        help="hangul (safe default: scan 122 only) or hangul-and-alt-right (optional: scans 100 and 122)",
    )
    parser.add_argument(
        "--out-dir",
        type=Path,
        metavar="DIR",
        help="Stage system/usr/keylayout/Vendor_17ef_Product_6271.kl with mode 0644",
    )
    args = parser.parse_args(argv)
    try:
        rendered = render_from_r2_source(args.source.read_bytes(), args.variant)
        if args.out_dir:
            print(stage_file(args.out_dir, rendered))
        else:
            sys.stdout.buffer.write(rendered)
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
