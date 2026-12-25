#!/usr/bin/env python3
"""Offline structural and policy verifier for TB710FU Tab Pen Pro activation patches."""

from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent

EXPECTED_WRITES = [
    ("/proc/pen_type", "5"),
    ("/proc/support_pen", "1"),
    ("/proc/haptics", "1"),
]

# nt36532_ts.ko copies exactly 1 byte from user space into a zeroed buffer and
# parses it with kstrtou8(..., 16). Values must be a single ASCII hex digit.
DRIVER_LIMITS = {
    "/proc/pen_type": (0, 5),      # touchscreen-service ioctl cmd 3 accepts "0".."5"
    "/proc/support_pen": (0, 3),   # nvt_support_pen_store clamps >3 to 0
    "/proc/haptics": (0, 1),       # nvt_haptics_store clamps >1 to 0; 1 => 8191 pressure
}


def fail(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def check_rc(path: Path) -> None:
    if not path.is_file():
        fail(f"missing rc file: {path}")
    raw = path.read_bytes()
    if b"\r" in raw:
        fail(f"CRLF line endings found in {path.name}")
    if not raw.endswith(b"\n"):
        fail(f"missing trailing newline in {path.name}")

    lines = raw.decode("utf-8").splitlines()
    triggers = []
    writes = []
    for ln, line in enumerate(lines, 1):
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if stripped.startswith("on "):
            triggers.append((ln, stripped))
        elif stripped.startswith("write "):
            parts = stripped.split()
            if len(parts) != 3:
                fail(f"{path.name}:{ln}: unexpected write syntax: {stripped!r}")
            _, node, val = parts
            if len(val) != 1 or not re.fullmatch(r"[0-9a-fA-F]", val):
                fail(
                    f"{path.name}:{ln}: {node} value {val!r} must be a single hex digit "
                    "(nt36532_ts.ko copies 1 byte)"
                )
            lo, hi = DRIVER_LIMITS.get(node, (-1, -1))
            ival = int(val, 16)
            if not (lo <= ival <= hi):
                fail(f"{path.name}:{ln}: {node} value {ival} outside driver range [{lo}, {hi}]")
            writes.append((node, val))
        else:
            fail(f"{path.name}:{ln}: unexpected init directive: {stripped!r}")

    if triggers != [(triggers[0][0], "on property:sys.boot_completed=1")] if triggers else True:
        fail(
            f"{path.name}: must trigger exclusively on 'on property:sys.boot_completed=1' "
            f"to run after Boot_Update_Firmware (got {triggers!r})"
        )
    if writes != EXPECTED_WRITES:
        fail(f"{path.name}: write sequence mismatch: got {writes!r}, expected {EXPECTED_WRITES!r}")


def check_cil_parens(path: Path) -> list[str]:
    if not path.is_file():
        fail(f"missing cil file: {path}")
    raw = path.read_bytes()
    if b"\r" in raw:
        fail(f"CRLF line endings found in {path.name}")
    if not raw.endswith(b"\n"):
        fail(f"missing trailing newline in {path.name}")

    statements = []
    depth = 0
    for ln, line in enumerate(raw.decode("utf-8").splitlines(), 1):
        code = line.split(";", 1)[0].strip()
        if not code:
            continue
        for ch in code:
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth < 0:
                    fail(f"{path.name}:{ln}: unmatched ')'")
        statements.append(code)
    if depth != 0:
        fail(f"{path.name}: unbalanced parentheses (depth={depth})")
    return statements


def check_pen_cil() -> None:
    cil = HERE / "gb-tb710fu-pen-proc.cil"
    stmts = check_cil_parens(cil)

    required = [
        "(type gb_nvt_pen_proc)",
        "(roletype object_r gb_nvt_pen_proc)",
        "(typeattributeset fs_type (gb_nvt_pen_proc))",
        "(typeattributeset proc_type (gb_nvt_pen_proc))",
        "(genfscon proc /pen_type (u object_r gb_nvt_pen_proc ((s0) (s0))))",
        "(genfscon proc /support_pen (u object_r gb_nvt_pen_proc ((s0) (s0))))",
        "(genfscon proc /haptics (u object_r gb_nvt_pen_proc ((s0) (s0))))",
        "(allow init gb_nvt_pen_proc (file (open getattr write)))",
        "(allow shell gb_nvt_pen_proc (file (getattr)))",
    ]
    if stmts != required:
        fail(f"{cil.name}: unexpected CIL statements:\n  got:      {stmts}\n  expected: {required}")

    # Guard against over-broad grants.
    joined = "\n".join(stmts)
    for forbidden in (
        "(allow init proc ",
        "(allow shell gb_nvt_pen_proc (file (read",
        "(allow shell gb_nvt_pen_proc (file (open",
        "(allow shell gb_nvt_pen_proc (file (write",
        "appdomain",
        "untrusted_app",
    ):
        if forbidden in joined:
            fail(f"{cil.name}: forbidden over-broad rule fragment {forbidden!r}")

    mapping_cil = HERE / "gb-tb710fu-pen-proc-mapping-34.0.cil"
    m_stmts = check_cil_parens(mapping_cil)
    if m_stmts != ["(typeattributeset proc_34_0 (gb_nvt_pen_proc))"]:
        fail(f"{mapping_cil.name}: unexpected mapping statements: {m_stmts!r}")


def main() -> None:
    check_rc(HERE / "gb-tb710fu-pen-enable.rc")
    check_rc(HERE / "vendor.lenovo.pen-enable.rc")
    check_pen_cil()
    print("OK: TB710FU Tab Pen Pro init .rc and SELinux .cil candidates verified.")


if __name__ == "__main__":
    main()
