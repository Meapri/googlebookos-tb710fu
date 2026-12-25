#!/usr/bin/env python3
"""Render a TB710FU review file to stdout or stage one validated input overlay."""

import argparse
import csv
import hashlib
import os
import re
import stat
import sys
import tempfile
import xml.etree.ElementTree as ET
from pathlib import Path


HERE = Path(__file__).resolve().parent
INPUT = HERE / "input"
GENERIC = "e5c3ab4a86e74e3b63a481117b5839f33d153da78bda5022f54a79f4507ccde3"
# For the two XML cases the original vendor client is absent in R2. Reproduce
# its input for local review only. Never bundle Lenovo firmware or APKs here.
ROW_XML = {
    "keyboard-xml": ("keyboard", "e21473aaee3b2336101430ff5486ccbdcbbf11c480824b1c75c3e9b6995a9515"),
    "pen-xml": ("penservice", "b0735497ee2d99b92f552ee36505f5579e4b261b53ef582bf993dad8f42143d5"),
}
FRAGMENTS = {
    "keyboard": ("keyboard.kl.inc", {0x0C038E: "LOCK", 0x0C0391: "MUTE", 0x0C0394: "FULLSCREEN"}),
    "pen-click": ("pen-click.kl.inc", {0x0C0614: "STYLUS_BUTTON_PRIMARY"}),
}
TARGETS = {
    "keyboard": Path("system/usr/keylayout/Vendor_17ef_Product_6271.kl"),
    "pen-click": Path("system/usr/keylayout/Vendor_17ef_Product_61a1.kl"),
    "pogo-idc": Path("system/usr/idc/Vendor_17ef_Product_6271.idc"),
}

# Regression checks on R2 Generic.kl, not a claim that each keycap emits a code.
SCANS = {
    1: "ESCAPE", 15: "TAB", 56: "ALT_LEFT", 99: "SYSRQ", 100: "ALT_RIGHT",
    113: "VOLUME_MUTE", 114: "VOLUME_DOWN", 115: "VOLUME_UP", 122: "KANA",
    123: "EISU", 125: "META_LEFT", 126: "META_RIGHT", 152: "LOCK",
    163: "MEDIA_NEXT", 164: "MEDIA_PLAY_PAUSE", 165: "MEDIA_PREVIOUS",
    166: "MEDIA_STOP", 224: "BRIGHTNESS_DOWN", 225: "BRIGHTNESS_UP",
    248: "MUTE", 368: "LANGUAGE_SWITCH", 372: "FULLSCREEN",
}
USAGES = {
    0x0C0065: "SCREENSHOT", 0x0C006F: "BRIGHTNESS_UP", 0x0C0070: "BRIGHTNESS_DOWN",
    0x0C01A2: "ALL_APPS", 0x0C029D: "LANGUAGE_SWITCH",
    0x0D0044: "STYLUS_BUTTON_PRIMARY", 0x0D005A: "STYLUS_BUTTON_SECONDARY",
}


def lines(data):
    # Only the ASCII, full-line-comment subset used by these inputs. Python's
    # splitlines()/split() would also accept separators Android doesn't parse.
    if not data.endswith(b"\n") or re.search(rb"[^\t\n -~]", data):
        raise ValueError("expected ASCII with LF line endings and a final newline")
    for number, line in enumerate(data.decode("ascii").split("\n"), 1):
        line = line.strip()
        if line and not line.startswith("#"):
            yield number, line


def layout(data):
    """Parse the pinned R2 subset. Scan, usage, axis, LED and sensor IDs are distinct."""
    rules = {}
    for number, line in lines(data):
        match = re.fullmatch(
            r"(key(?:\s+usage)?|axis|led|sensor)\s+(0x[0-9a-fA-F]+|0|[1-9][0-9]*)"
            r"\s+([A-Z0-9_]+)(?:\s+([A-Z_]+))?", line
        )
        if not match:
            raise ValueError(f"invalid KL declaration at line {number}")
        kind, code, label, qualifier = match.groups()
        kind = kind.split()[-1]
        key = (kind, int(code, 0))
        if key in rules:
            raise ValueError(f"duplicate {kind} {code} at line {number}")
        rules[key] = (label, qualifier)
    return rules


def render_layout(case, source, fragment, hangul=False):
    # Only called with a digest-checked base or the private self-test vector.
    # Compare the entire resulting map, including all labels and policy flags.
    expected = layout(source)
    labels = {label for (kind, _), (label, _) in expected.items() if kind in ("key", "usage")}
    if hangul:
        # lenovo_keyboard.ko hid_to_sc[0x90] = KEY_HANGEUL. Never steal Alt_R.
        if (case != "keyboard" or expected.get(("key", 122)) != ("KANA", None)
                or "LANGUAGE_SWITCH" not in labels):
            raise ValueError("expected scan 122 KANA on the Yoga Tab keyboard")
        source = source.replace(b"key 122   KANA\n", b"key 122   LANGUAGE_SWITCH\n")
        expected["key", 122] = ("LANGUAGE_SWITCH", None)
    for code, label in FRAGMENTS[case][1].items():
        if ("usage", code) in expected or label not in labels:
            raise ValueError(f"duplicate usage or non-R2 key label: {code:#x} {label}")
        expected["usage", code] = (label, None)
    result = source + b"\n" + fragment
    if layout(result) != expected:
        raise ValueError(f"{case}: unreviewed code, label or flag in rendered KL")
    return result


def validate_idc(data):
    # VID:PID matches the keyboard as well as the touchpad. Forbid type,
    # calibration, keyboard.layout and per-gesture overrides on this shared ID.
    settings = {}
    for number, line in lines(data):
        match = re.fullmatch(r"([\w.]+)\s*=\s*([01])", line)
        if not match or match[1] in settings:
            raise ValueError(f"invalid or duplicate IDC setting at line {number}")
        settings[match[1]] = match[2]
    if settings != {"device.internal": "0"}:
        raise ValueError("only device.internal = 0 is reviewed for the shared pogo ID")
    return data


def reference_diff(path):
    """Recreate one held text file as a local review-only patch."""
    with (HERE / "evidence/held.tsv").open(encoding="utf-8", newline="") as table:
        matches = [
            row["row_path"] for row in csv.DictReader(table, delimiter="\t")
            if Path(row["row_path"]).name == path.name
        ]
    if len(matches) != 1 or not re.fullmatch(r"/(?:system|apex)/[\w./-]+", matches[0]):
        raise ValueError("expected one exact ROW basename listed in evidence/held.tsv")
    name = matches[0]
    if ".." in Path(name).parts or Path(name).suffix not in (".idc", ".kl", ".xml", ".conf"):
        raise ValueError("invalid reference path")
    with (HERE / "evidence/files.tsv").open(encoding="utf-8", newline="") as table:
        rows = [r for r in csv.DictReader(table, delimiter="\t") if r["path"] == name]
    if len(rows) != 1 or rows[0]["r2_sha256"] != "-":
        raise ValueError("expected a ROW-only reference")
    source = path.read_bytes()
    if hashlib.sha256(source).hexdigest() != rows[0]["row_sha256"]:
        raise ValueError("input differs from the audited ROW bytes")
    # Preserve CRLF and files without a final newline. Never target a live
    # Android partition, including for legacy app permission XML.
    lines = source.removesuffix(b"\n").split(b"\n")
    header = f"--- /dev/null\n+++ b/review-only/ROW{name}\n@@ -0,0 +1,{len(lines)} @@\n"
    body = b"".join(b"+" + line + b"\n" for line in lines)
    if not source.endswith(b"\n"):
        body += b"\\ No newline at end of file\n"
    return header.encode() + body


def render(case, source, hangul=False):
    if case == "pogo-idc":
        return validate_idc((INPUT / TARGETS[case].name).read_bytes())
    digest = hashlib.sha256(source).hexdigest()
    if case in ROW_XML:
        tag, expected = ROW_XML[case]
        if digest != expected or ET.fromstring(source).tag != tag:
            raise ValueError("expected the exact ROW XML for this case")
        return source
    if digest != GENERIC:
        raise ValueError("expected the unmodified R2 /system/usr/keylayout/Generic.kl")
    fragment = (INPUT / FRAGMENTS[case][0]).read_bytes()
    return render_layout(case, source, fragment, hangul)


def stage(root, case, data):
    """Write exactly one new file below a local staging root, independent of umask."""
    root = root.resolve()
    if root == Path(root.anchor):
        raise ValueError("expected a local staging directory")
    target = root / TARGETS[case]
    if target.resolve() != target:
        raise ValueError(f"symlink in overlay path: {target}")
    target.parent.mkdir(parents=True, exist_ok=True)
    out = target.open("xb")
    try:
        with out:
            out.write(data)
            os.fchmod(out.fileno(), 0o644)
        if stat.S_IMODE(target.stat().st_mode) != 0o644 or target.read_bytes() != data:
            raise ValueError(f"staged bytes or permissions differ: {target}")
    except (OSError, ValueError):
        target.unlink(missing_ok=True)
        raise
    return target


def verify(generic):
    """Exercise all targets without installing files or distributing an image."""
    inputs = {name for name, _ in FRAGMENTS.values()} | {TARGETS["pogo-idc"].name}
    actual = {p.name for p in INPUT.iterdir() if p.name.endswith((".kl", ".kl.inc", ".idc"))}
    if actual != inputs:
        raise ValueError("unexpected or missing input file")
    if generic:
        source = generic.read_bytes()
        basis = "R2 Generic.kl (SHA-256 checked)"
    else:
        # Small, non-installable test vector. Only --verify uses this branch.
        scans = "".join(f"key {n}   {label}\n" for n, label in SCANS.items())
        usages = "".join(f"key usage {n:#x} {label} FALLBACK_USAGE_MAPPING\n"
                         for n, label in USAGES.items())
        source = (scans + usages).encode("ascii")
        basis = "built-in test vector (pass --verify PATH for R2)"
    with tempfile.TemporaryDirectory() as tmp:
        for case, hangul in (("keyboard", False), ("keyboard", True),
                             ("pen-click", False), ("pogo-idc", False)):
            if generic or case == "pogo-idc":
                data = render(case, source, hangul)
            else:
                fragment = (INPUT / FRAGMENTS[case][0]).read_bytes()
                data = render_layout(case, source, fragment, hangul)
            if case in FRAGMENTS:
                rules = layout(data)
                for code, label in SCANS.items():
                    expected = "LANGUAGE_SWITCH" if hangul and code == 122 else label
                    if rules.get(("key", code)) != (expected, None):
                        raise ValueError(f"{case}: scan {code} changed")
                for code, label in USAGES.items():
                    if rules.get(("usage", code)) != (label, "FALLBACK_USAGE_MAPPING"):
                        raise ValueError(f"{case}: HID fallback {code:#x} changed")
            root = Path(tmp) / ("ko" if hangul else "default")
            stage(root, case, data)

    valid = (INPUT / FRAGMENTS["keyboard"][0]).read_bytes()
    invalid = [
        (render, ("keyboard", source + b"\n")),
        (render_layout, ("keyboard", source, valid + b"key 0x7a LANGUAGE_SWITCH\n")),
        (render_layout, ("keyboard", source, valid + b"key usage 0x0C038E LOCK\n")),
        (render_layout, ("keyboard", source, valid.replace(b" LOCK\n", b" SCREEN_LOCK\n"))),
        (render_layout, ("keyboard", source, valid + b"key usage bad LOCK\n")),
        (validate_idc, (b"device.internal = 0\ndevice.internal = 1\n",)),
        (validate_idc, (b"device.internal = 0\ntouch.deviceType = pointer\n",)),
        (validate_idc, (b"device.internal 0\n",)),
    ]
    for index, (check, args) in enumerate(invalid, 1):
        try:
            check(*args)
        except ValueError:
            continue
        raise ValueError(f"invalid test case {index} accepted")
    print(f"PASS: {basis}, 2 KL targets (+ Hangul variant), 1 IDC, 0644, "
          f"{len(invalid)} invalid inputs rejected")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("case", nargs="?", choices=(*TARGETS, *ROW_XML, "row-diff"))
    parser.add_argument("source", nargs="?", type=Path, help="R2 Generic.kl or original ROW file")
    parser.add_argument("--hangul", action="store_true",
                        help="keyboard only: map KEY_HANGEUL to LANGUAGE_SWITCH")
    parser.add_argument("--out-dir", type=Path, metavar="DIR",
                        help="stage an input file under DIR/system/usr with mode 0644")
    parser.add_argument("--verify", nargs="?", const=True, type=Path, metavar="GENERIC.KL",
                        help="self-test all input overlays, optionally against the full R2 file")
    args = parser.parse_intermixed_args()
    try:
        if args.verify:
            if args.case or args.hangul or args.out_dir:
                parser.error("--verify is a standalone check")
            verify(None if args.verify is True else args.verify)
            return
        if not args.case or (args.case != "pogo-idc" and not args.source):
            parser.error("supply CASE SOURCE, pogo-idc, or --verify [GENERIC.KL]")
        if args.case == "pogo-idc" and args.source:
            parser.error("pogo-idc takes no source")
        if args.hangul and args.case != "keyboard":
            parser.error("--hangul requires keyboard")
        if args.out_dir and args.case not in TARGETS:
            parser.error("ROW reference data is for stdout review only")
        if args.case == "row-diff":
            result = reference_diff(args.source)
        else:
            result = render(args.case, args.source.read_bytes() if args.source else None, args.hangul)
        if args.out_dir:
            print(stage(args.out_dir, args.case, result))
            return
    except (OSError, ValueError, ET.ParseError) as error:
        parser.error(str(error))
    sys.stdout.buffer.write(result)


if __name__ == "__main__":
    main()
