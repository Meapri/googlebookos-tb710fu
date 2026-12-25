#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Stock recovery only. The existing installer bridge owns all USB operations.
set -euo pipefail
umask 077

# As in install/install.sh, exec keeps this PID. Keep the lid open as well.
if [ "$(uname -s)" = Darwin ] && command -v caffeinate >/dev/null 2>&1; then
    for arg in "$@"; do
        if [ "$arg" = --execute ]; then
            caffeinate -i -w "$$" </dev/null >/dev/null 2>&1 &
            break
        fi
    done
fi

# Preserve the original terminal separately from the Python source on stdin.
exec python3 -I -B -u - "$0" "$@" 3<&0 <<'PYTHON'
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib

SCRIPT = Path(sys.argv[1]).resolve()
ROOT = SCRIPT.parents[1]
BRIDGE = SCRIPT.parent / "install/edl_bridge.py"
ASSETS = Path.home() / "Workspace/personal/tb710fu-assets"
HOST = Path(os.environ.get("GB_HOST_DIR") or (ASSETS if ASSETS.is_dir() else ROOT.parent))
SECTOR = 4096
REQUIRED = ("super", "boot_a", "init_boot_a", "vendor_boot_a", "vbmeta_system_a", "vbmeta_a")
OPTIONAL = ("dtbo_a", "recovery_a")
PROTECTED = ("persist", "fsg", "modemst1", "modemst2", "fsc")
ORDER = REQUIRED[:4] + OPTIONAL + REQUIRED[4:]
SUFFIXES = ("", ".img", ".bin", ".raw")


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def options():
    parser = argparse.ArgumentParser(
        prog=SCRIPT.name, allow_abbrev=False,
        description="TB710FU ROW slot A stock restore. Default: verify and plan offline, without USB.",
        epilog="""Use this tablet's own trusted, rollback-compatible full raw images. SHA256SUMS
must list every image in one flat directory (partition name, .img, .bin or .raw).
Required: super, boot_a, init_boot_a, vendor_boot_a, vbmeta_system_a, vbmeta_a.
Optional: dtbo_a, recovery_a. A full super replaces its LP metadata and contents.
When backed up, pvmfw_a is compared with the device and never written.
Execution needs temporary disk space for the selected images, an interactive
terminal and exactly one 05c6:9008 device. No automatic erase, retry or reset.
If backup-manifest.json exists, its UFS identity and checksums must match.
Type RESTORE followed by the expected UFS serial (YES for an unbound backup).
Host tools: $GB_HOST_DIR, ~/Workspace/personal/tb710fu-assets, or ../.""",
        formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("directory", metavar="DIR", nargs="?", type=Path, help="stock backup directory")
    parser.add_argument("--backup", "--backup-dir", type=Path, metavar="DIR", help="alternative to positional DIR")
    parser.add_argument("--serial", help="expected UFS storage serial (different from ADB)")
    parser.add_argument("--loader", type=Path, default=HOST / "stock/xbl_s_devprg_ns.melf")
    parser.add_argument("--edl-client", type=Path, default=HOST / "edl-host")
    parser.add_argument("--python", default=str(HOST / "edl-python/bin/python"))
    parser.add_argument("--libusb", help="explicit libusb-1.0 path, otherwise use installer discovery")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", "--plan", action="store_true", help="verify and print the plan only (default)")
    mode.add_argument("--execute", action="store_true", help="probe UFS, check GPT and require typed confirmation")
    parser.add_argument("--allow-persist-restore", action="store_true",
                        help="DANGER: also restore present calibration/modem images after a second confirmation")
    args = parser.parse_args(sys.argv[2:])
    if bool(args.directory) == bool(args.backup):
        parser.error("supply one backup directory, as DIR or --backup DIR")
    if args.serial is not None and not valid_serial(args.serial):
        parser.error("invalid UFS serial")
    args.backup = (args.backup or args.directory).resolve()
    args.loader = args.loader.absolute()
    args.edl_client = args.edl_client.resolve()
    if args.libusb is not None:
        require(args.libusb, "--libusb cannot be empty")
        if os.path.isfile(args.libusb) or "/" in args.libusb:
            args.libusb = os.path.abspath(args.libusb)
    return args


def valid_serial(value):
    return isinstance(value, str) and value != "0" and re.fullmatch(r"[A-Za-z0-9_-]{1,64}", value)


def check_identity(identity):
    require(identity["memory"] == "ufs" and identity["sector_bytes"] == SECTOR
            and type(identity["luns"]) is int and 1 <= identity["luns"] <= 8
            and valid_serial(identity["serial"]), "unsupported UFS identity")


def regular(path):
    require(not path.is_symlink() and path.is_file(), f"expected a regular non-symlink file: {path}")


def verify(path, expected, snapshot=None):
    regular(path)
    # Changing the original backup during confirmation cannot change a staged write.
    source = path
    if snapshot is not None:
        source = snapshot / path.name
        shutil.copyfile(path, source)
        source.chmod(0o400)
    digest = hashlib.sha256()
    with source.open("rb") as stream:
        for block in iter(lambda: stream.read(4 * 1024 * 1024), b""):
            digest.update(block)
    require(digest.hexdigest() == expected, f"SHA-256 mismatch: {path.name}")
    return source


def backup_identity(args, hashes, pins):
    # edl-backup-stock.sh publishes this record last. Standalone SHA256SUMS
    # backups remain usable, but cannot identify their original tablet.
    path = args.backup / "backup-manifest.json"
    if not os.path.lexists(path):
        if args.serial is None:
            print("WARNING: backup has no UFS binding. Check the probed serial or pass --serial.")
        return None
    regular(path)
    require(path.stat().st_size <= 65536, "oversized backup-manifest.json")
    record = json.loads(path.read_bytes())
    require(record["schema"] == 1 and record["slot"] == "a" and record["hashes"] == hashes
            and record["client"] == pins[0] and record["loader_sha256"] == pins[1],
            "backup-manifest.json disagrees with SHA256SUMS, installer pins or active slot A")
    identity = record["identity"]
    check_identity(identity)
    require(args.serial is None or args.serial == identity["serial"], "--serial differs from backup UFS serial")
    args.serial = identity["serial"]
    print(f"Backup UFS serial: {args.serial}")
    return identity


def backup_plan(args, snapshot, pins):
    manifest = args.backup / "SHA256SUMS"
    regular(manifest)
    require(manifest.stat().st_size <= 1024 * 1024, "oversized SHA256SUMS")
    hashes = {}
    for number, line in enumerate(manifest.read_text(encoding="utf-8").splitlines(), 1):
        if not line or line.startswith("#"):
            continue
        match = re.fullmatch(r"([0-9a-fA-F]{64}) [ *](?:\./)?([A-Za-z0-9_][A-Za-z0-9_.+-]*)", line)
        require(match, f"invalid or unsafe SHA256SUMS line {number}: use flat filenames")
        digest, name = match.groups()
        require(name not in hashes and name != "SHA256SUMS", f"duplicate or invalid SHA256SUMS entry: {name}")
        hashes[name] = digest.lower()
    for path in args.backup.iterdir():
        if path.name in ("SHA256SUMS", ".DS_Store") or path.name.startswith("._"):
            continue
        if path.suffix.lower() in SUFFIXES and not path.is_dir():
            require(path.name in hashes, f"image missing from SHA256SUMS: {path.name}")

    identity = backup_identity(args, hashes, pins)
    selected = {}
    for partition in ORDER + PROTECTED + ("pvmfw_a",):
        names = [partition + suffix for suffix in SUFFIXES if partition + suffix in hashes]
        require(len(names) <= 1, f"ambiguous backup for {partition}")
        require(names or partition not in REQUIRED, f"required backup missing: {partition}")
        if names and (partition not in PROTECTED or args.allow_persist_restore):
            selected[partition] = names[0]

    # Stock 059 vbmeta_system includes a hash descriptor for pvmfw. Check
    # compatibility without ever adding firmware to the program allowlist.
    pvmfw = selected.pop("pvmfw_a", None)
    for name in hashes:
        regular(args.backup / name)
    required = sum((args.backup / name).stat().st_size for name in selected.values())
    print(f"Temporary space for execution: {required:,} bytes")
    if snapshot:
        require(shutil.disk_usage(snapshot).free >= required, "insufficient temporary disk space; check TMPDIR")

    # Verify the entire manifest, including images we must never program.
    files = {}
    for name, digest in hashes.items():
        if name in selected.values():
            print(f"  {'Stage and verify' if snapshot else 'Verify'} {name}")
        files[name] = verify(args.backup / name, digest, snapshot if name in selected.values() else None)
    plan = {}
    for partition, name in selected.items():
        path = files[name]
        size = path.stat().st_size
        require(size > 0 and size % SECTOR == 0, f"{name} must be a nonempty, 4096-byte aligned raw dump")
        with path.open("rb") as stream:
            require(stream.read(4) != b"\x3a\xff\x26\xed", f"sparse image refused: {name}")
        plan[partition] = (path, size // SECTOR, hashes[name])
    print(f"SHA256SUMS OK: {len(hashes)} files verified")
    return plan, identity, hashes.get(pvmfw)


# Use the installer pins as the single source of truth, just like setup-macos-host.sh.
def installer_pins():
    source = (ROOT / "crates/gb-installer/src/edl.rs").read_text(encoding="utf-8")
    def pin(key, length):
        matches = re.findall(r'pub const ' + key + r': &str =\s*"([0-9a-f]+)";', source)
        require(len(matches) == 1 and len(matches[0]) == length, f"missing or ambiguous installer pin: {key}")
        return matches[0]
    return pin("CLIENT_COMMIT", 40), pin("PROGRAMMER_SHA256", 64)


def check_client(client, commit):
    regular(client / "edl.py")
    def git(*args):
        return subprocess.check_output(["git", "--no-optional-locks", "-C", str(client), *args],
                                       timeout=15, text=True).strip()
    require(git("rev-parse", "HEAD") == commit, f"edl-host must be pinned to {commit}")
    require(not git("status", "--porcelain"), "edl-host has modifications or untracked files")


# Run the same imports and architecture-aware libusb lookup as the bridge,
# without calling connect(), enumerating a device or uploading a programmer.
CHECK_BACKEND = """
import runpy, sys
bridge = runpy.run_path(sys.argv[1])
if sys.version_info < bridge["MIN_CLIENT_PYTHON"]:
    sys.exit("edl-python requires Python 3.10 or newer")
sys.path.insert(0, sys.argv[2])
try:
    import usb.core, usb.backend.libusb1
    from edlclient.Library.Connection.usblib import usb_class
    from edlclient.Library.firehose import firehose
    from edlclient.Library.firehose_client import firehose_client
    bridge["find_backend"](usb.backend.libusb1.get_backend, sys.argv[3] or None)
except ImportError as error:
    sys.exit(bridge["missing_dependency"](error, sys.argv[2]))
except RuntimeError as error:
    sys.exit(str(error))
"""


class Device:
    def __init__(self, args, work, loader, pins, expected):
        self.args, self.work, self.loader, self.pins = args, work, loader, pins
        self.identity = None
        self.call("probe")
        self.serial = self.identity["serial"]
        require(args.serial is None or self.serial == args.serial, "wrong UFS serial; no writes sent")
        require(expected is None or self.identity == expected, "UFS identity differs from backup; no writes sent")
        print(f"Connected UFS serial: {self.serial} ({self.identity['luns']} LUNs)")

    def call(self, operation, **fields):
        check_client(self.args.edl_client, self.pins[0])
        verify(self.loader, self.pins[1])
        request = dict(operation=operation, loader=str(self.loader), client=str(self.args.edl_client),
                       libusb=self.args.libusb, serial=self.serial if self.identity else "", **fields)
        size = fields.get("sectors", 0) * SECTOR
        with tempfile.TemporaryDirectory(dir=self.work) as temporary:
            src, dst = Path(temporary) / "request.json", Path(temporary) / "response.json"
            src.write_text(json.dumps(request), encoding="utf-8")
            subprocess.run([self.args.python, "-I", "-B", str(BRIDGE), str(src), str(dst)],
                           cwd=temporary, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                           timeout=900 + size // (4 * 1024 * 1024), check=True)
            regular(dst)
            reply = json.loads(dst.read_bytes())
        require(isinstance(reply, dict) and reply.get("schema_version") == 1 and reply.get("ok") is True,
                "invalid EDL response")
        identity = reply["identity"]
        check_identity(identity)
        require(self.identity is None or identity == self.identity, "UFS identity changed")
        self.identity = identity
        if operation == "program":
            require(reply.get("sha256") == fields["sha256"], "device SHA-256 mismatch")
        return reply

    def check_digest(self, lun, start, count, digest, label):
        reply = self.call("digest", lun=lun, start_sector=start, sectors=count)
        require(reply.get("sha256") == digest, f"{label}: device SHA-256 mismatch; no writes sent")

    def read(self, lun, start, count):
        require(0 < count <= 4096 and 0 <= start < start + count < 2**40, "invalid GPT read range")
        output = self.work / "readback"
        self.call("read", lun=lun, start_sector=start, sectors=count, path=str(output))
        regular(output)
        require(output.stat().st_size == count * SECTOR, "short GPT readback")
        data = output.read_bytes()
        output.unlink()
        return data


def header(device, lun, lba):
    data = device.read(lun, lba, 1)
    magic, revision, size, crc, reserved, here = struct.unpack_from("<8sIIIIQ", data)
    require(magic == b"EFI PART" and revision == 0x10000 and reserved == 0 and here == lba
            and 92 <= size <= SECTOR, f"invalid GPT header on LUN {lun}")
    require(zlib.crc32(data[:16] + bytes(4) + data[20:size]) == crc, "GPT header CRC mismatch")
    if lun == 0 and lba == 1:
        # Detect unsupported or unreliable device digests before writing super.
        device.check_digest(lun, lba, 1, hashlib.sha256(data).hexdigest(), "GPT digest preflight")
    return struct.unpack_from("<QQQ16sQIII", data, 32)


def layout(device):
    # Match gb-installer's GPT checks. Never trust sector offsets in a backup
    # or the development tablet's layout. Check *all* entries for overlaps.
    partitions, active = {}, {}
    for lun in range(device.identity["luns"]):
        end, first, last, guid, table, count, width, crc = header(device, lun, 1)
        require(1 <= count <= 65536 and 128 <= width <= 4096 and width % 8 == 0
                and count * width <= 16 * 1024 * 1024, "unsupported GPT geometry")
        sectors = (count * width + SECTOR - 1) // SECTOR
        require(2 <= table and table + sectors <= first <= last < end < 2**40 and end >= 16,
                "invalid GPT bounds")
        backup = header(device, lun, end)
        other = backup[4]
        require(backup == (1, first, last, guid, other, count, width, crc)
                and last < other and other + sectors <= end, "backup GPT geometry differs")
        entries = device.read(lun, table, sectors)[:count * width]
        require(zlib.crc32(entries) == crc and entries == device.read(lun, other, sectors)[:len(entries)],
                "GPT entries disagree or CRC failed")
        ranges = []
        for offset in range(0, len(entries), width):
            entry = entries[offset:offset + width]
            if entry[:16] == bytes(16):
                continue
            name = entry[56:128].decode("utf-16le").rstrip("\0")
            start, stop, flags = struct.unpack_from("<QQQ", entry, 32)
            require(name and "\0" not in name and name not in partitions and first <= start <= stop <= last,
                    f"duplicate or invalid GPT partition: {name!r}")
            ranges.append((start, stop))
            partitions[name] = (lun, start, stop - start + 1)
            if name in ("boot_a", "boot_b"):
                active[name] = bool(flags & (1 << 50))
        ranges.sort()
        require(all(a[1] < b[0] for a, b in zip(ranges, ranges[1:])), "overlapping GPT partitions")
    require(active == {"boot_a": True, "boot_b": False}, "slot A must already be active")
    return partitions


def confirm(terminal, phrase):
    print(f"Type {phrase} to continue: ", end="", flush=True)
    require(terminal.readline() == phrase + "\n", "confirmation cancelled; no writes sent")


def restore(args, work, loader, pins, plan, expected, pvmfw):
    print("Keep AC and USB connected and the lid open. Checking the live UFS identity and both GPTs...")
    device = Device(args, work, loader, pins, expected)
    partitions = layout(device)
    if pvmfw:
        require("pvmfw_a" in partitions, "pvmfw_a missing; cannot verify stock firmware compatibility")
        device.check_digest(*partitions["pvmfw_a"], pvmfw, "preserved pvmfw_a")
    for name, (_, sectors, _) in plan.items():
        require(name in ORDER or (args.allow_persist_restore and name in PROTECTED),
                f"partition outside restore allowlist: {name}")
        require(name in partitions, f"missing GPT partition: {name}")
        lun, start, count = partitions[name]
        require(count == sectors, f"{name}: image size differs from the full GPT partition")
        print(f"  {name}: LUN {lun}, start {start}, sectors {count}")
    with open(3, encoding="utf-8") as terminal:
        confirm(terminal, "RESTORE " + (args.serial or "YES"))
        if any(name in PROTECTED for name in plan):
            print("DANGER: overwriting device-specific calibration and modem data may permanently break radio or sensors.")
            confirm(terminal, "RESTORE PERSIST " + device.serial)
    for name, (path, count, digest) in plan.items():
        lun, start, _ = partitions[name]
        print(f"Writing {name} ...")
        device.call("program", lun=lun, start_sector=start, sectors=count, path=str(path), sha256=digest)
        print(f"Verified {name}: device SHA-256 OK")
    print("Stock writes verified. The tablet remains in EDL. No reset was sent.")
    print("After backing up personal data, boot matching stock recovery using your tested procedure.")
    print("For a clean boot select Wipe data/factory reset (ERASES ALL USER DATA), then Reboot system now.")
    print("Device hashes do not establish rollback compatibility or a successful boot.")


def main():
    args = options()
    if args.execute:
        require(os.isatty(3), "--execute requires interactive terminal confirmation (no pipes)")
    print("EXECUTE: stock recovery" if args.execute else "DRY-RUN: offline restore plan; no USB or device writes")
    print("Use only this TB710FU's own trusted compatible stock backup. Full super includes LP metadata.")
    if args.allow_persist_restore:
        print("DANGER: --allow-persist-restore includes backed-up calibration/modem partitions. Use only on the original device!")
    else:
        print("SKIP protected partitions: " + ", ".join(PROTECTED))
    regular(BRIDGE)
    pins = installer_pins()
    with tempfile.TemporaryDirectory(prefix="tb710fu-restore-") as temporary, BRIDGE.open("rb") as lock:
        work = Path(temporary)
        if args.execute:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        snapshot = work / "images" if args.execute else None
        if snapshot:
            snapshot.mkdir()
        loader = verify(args.loader, pins[1], work if args.execute else None)
        print(f"Stock loader SHA-256 OK: {pins[1]}")
        check_client(args.edl_client, pins[0])
        python = shutil.which(args.python)
        require(python, f"edl-python executable missing: {args.python}")
        args.python = os.path.abspath(python)  # Preserve the venv symlink.
        result = subprocess.run([args.python, "-I", "-B", "-c", CHECK_BACKEND, str(BRIDGE),
                                 str(args.edl_client), args.libusb or ""], cwd=work, timeout=30)
        require(result.returncode == 0, "edl-python or libusb preflight failed")
        print("edl-host, edl-python and libusb OK")
        plan, expected, pvmfw = backup_plan(args, snapshot, pins)
        if pvmfw:
            print("  compare pvmfw_a with the live device before writing (preserved)")
        for name, (path, sectors, digest) in plan.items():
            print(f"  program {name} <- {path.name} ({sectors} sectors), verify SHA-256 {digest}")
        if args.execute:
            restore(args, work, loader, pins, plan, expected, pvmfw)
        else:
            command = [str(SCRIPT), "--backup", str(args.backup), "--loader", str(args.loader),
                       "--edl-client", str(args.edl_client), "--python", args.python]
            if args.libusb:
                command += ["--libusb", args.libusb]
            if args.serial:
                command += ["--serial", args.serial]
            if args.allow_persist_restore:
                command += ["--allow-persist-restore"]
            print("Review before running. Execution reads the live GPT and checks every range before writing:")
            print(shlex.join(command + ["--execute"]))


try:
    main()
except (OSError, ValueError, RuntimeError, KeyError, TypeError, subprocess.SubprocessError, KeyboardInterrupt) as error:
    sys.exit(f"Restore stopped: {error or 'interrupted'}. No automatic retry or reset. If a write started, stay in EDL.")
PYTHON
