#!/usr/bin/env python3
"""Render one review file to stdout from verified local, unpacked image bytes."""

import argparse
import csv
import hashlib
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


HERE = Path(__file__).resolve().parent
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


def entries(text):
    for line in text.splitlines():
        fields = line.partition("#")[0].split()
        if fields:
            yield fields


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


def render(case, source):
    digest = hashlib.sha256(source).hexdigest()
    if case in ROW_XML:
        tag, expected = ROW_XML[case]
        if digest != expected or ET.fromstring(source).tag != tag:
            raise ValueError("expected the exact ROW XML for this case")
        return source
    if digest != GENERIC:
        raise ValueError("expected the unmodified R2 /system/usr/keylayout/Generic.kl")
    filename, expected = FRAGMENTS[case]
    fragment = (HERE / "input" / filename).read_bytes()
    labels, usages = set(), set()
    for fields in entries(source.decode("utf-8")):
        if fields[0] == "key":
            if fields[1] == "usage":
                usages.add(int(fields[2], 0))
                labels.add(fields[3])
            else:
                labels.add(fields[2])
    extra = {}
    for fields in entries(fragment.decode("utf-8")):
        if len(fields) != 4 or fields[:2] != ["key", "usage"]:
            raise ValueError("only key usage entries are permitted in a fragment")
        usage = int(fields[2], 0)
        if usage in usages or usage in extra or fields[3] not in labels:
            raise ValueError("duplicate usage or non-R2 key label")
        extra[usage] = fields[3]
    if extra != expected:
        raise ValueError("fragment differs from the reviewed usage map")
    return source + b"\n" + fragment


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("case", choices=(*FRAGMENTS, *ROW_XML, "row-diff"))
    parser.add_argument("source", type=Path, help="R2 Generic.kl or the original ROW input")
    args = parser.parse_args()
    try:
        if args.case == "row-diff":
            result = reference_diff(args.source)
        else:
            result = render(args.case, args.source.read_bytes())
    except (OSError, ValueError, ET.ParseError) as error:
        parser.error(str(error))
    sys.stdout.buffer.write(result)


if __name__ == "__main__":
    main()
