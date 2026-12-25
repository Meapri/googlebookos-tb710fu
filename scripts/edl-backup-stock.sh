#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# TB710FU only. No EDL commands until --execute. See also edl-upgrade-stock-059.sh.
# Both launchers use this preflight, GPT reader and the installer's EDL bridge.
# Bash 3.2 on macOS, with the pinned client's isolated Python environment.

stock_launch() {
    set -euo pipefail
    umask 077
    local module=$1 dir assets python arg
    shift
    dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
    assets=${GB_HOST_DIR:-"$HOME/Workspace/personal/tb710fu-assets"}
    if [ -z "${GB_HOST_DIR:-}" ] && [ ! -d "$assets" ]; then assets=$dir/../..; fi
    python=$assets/edl-python/bin/python
    local previous=
    for arg in "$@"; do
        case "$arg" in
            -h|--help) python=python3; break ;;
            --python=*) python=${arg#--python=} ;;
            *) if [ "$previous" = --python ]; then python=$arg; fi ;;
        esac
        previous=$arg
    done
    if ! command -v -- "$python" >/dev/null; then
        echo "Missing edl-python at $python. Set GB_HOST_DIR or pass --python PATH." >&2
        exit 1
    fi
    # Keep the operator's actual stdin on fd 3. stdin itself carries Python code.
    exec "$python" -I -B - "$dir" "$assets" "$@" 3<&0 < <(stock_common; "$module"; stock_entry)
}

stock_entry() {
    cat <<'PYTHON'
if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt) as error:
        sys.exit(f"STOP: {error or 'interrupted'}. No automatic retry or reboot.")
PYTHON
}

stock_common() {
    cat <<'PYTHON'
import argparse
import ctypes.util
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import struct
import subprocess
import sys
import tempfile
import zlib

SCRIPTS = Path(sys.argv[1]).resolve()
ASSETS = Path(sys.argv[2]).resolve()
STOCK = ASSETS / "stock"
if not STOCK.is_dir() and (ASSETS / "assets/stock").is_dir():
    STOCK = ASSETS / "assets/stock"
sys.path.insert(0, str(SCRIPTS / "install"))
import edl_bridge as bridge

LOADER = "xbl_s_devprg_ns.melf"
LOADER_SHA = "87f8f12681b556258a5c30df95595d4b9fa624e34f0181f25840fdb80b208dc5"
CLIENT = "2f8e89a848afaaef68997fcbcb5b178d958d497b"
SOURCE = "ZUI_17.5.04.025_251127_ROW"
TARGET = "ZUI_17.5.04.059_260327_ROW"
SECTOR = 4096
CHUNK = 64 * 1024**2
# (LUN, first 4096-byte sector, sector count), from ROW 059 image/gpt_main*.bin.
# Read the live GPT for backups. The upgrade additionally requires exact geometry.
# 059 vbmeta_system contains a hash descriptor for pvmfw, so save that too.
RECOVERY = {
    "boot_a": (4, 112006, 24576),
    "init_boot_a": (4, 340102, 2048),
    "vendor_boot_a": (4, 281670, 24576),
    "vbmeta_system_a": (0, 4990344, 16),
    "vbmeta_a": (4, 136634, 16),
    "persist": (0, 904, 8192),
    "dtbo_a": (4, 136650, 6144),
    "recovery_a": (4, 313990, 25600),
    "pvmfw_a": (4, 342166, 256),
    "super": (0, 9608, 4980736),  # take the small recovery images first
}
GPT_FILES = [f"gpt_{side}{lun}.bin" for lun in range(6) for side in ("main", "backup")]
MANIFEST = "backup-manifest.json"
FILES = GPT_FILES + [name + ".img" for name in RECOVERY]


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def arguments(script, description):
    p = argparse.ArgumentParser(prog="scripts/" + script, description=description, allow_abbrev=False)
    p.add_argument("--edl-client", type=Path, default=ASSETS / "edl-host", help="pinned edl-host checkout")
    p.add_argument("--python", help="EDL Python 3.10+ (default $GB_HOST_DIR/edl-python/bin/python)")
    p.add_argument("--loader", type=Path, help="default " + str(STOCK / LOADER))
    p.add_argument("--libusb", help="optional explicit libusb-1.0 library")
    mode = p.add_mutually_exclusive_group()
    mode.add_argument("--dry-run", "--plan", action="store_true", help="offline preview (default)")
    mode.add_argument("--execute", action="store_true", help="allow USB access to one 05c6:9008 tablet")
    return p


def regular(path):
    require(not path.is_symlink() and path.is_file(), f"expected regular file: {path}")
    return path.stat().st_size


def sha(path):
    regular(path)
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(4 << 20), b""):
            h.update(block)
    return h.hexdigest()


def preflight(args):
    loader = args.loader or STOCK / LOADER
    require(sha(loader) == LOADER_SHA, f"{loader} loader SHA-256 mismatch")
    require(sys.version_info >= (3, 10), "use edl-python with Python 3.10+")
    client = args.edl_client.resolve()
    regular(client / "edl.py")
    def git(*cmd):
        return subprocess.check_output(["git", "--no-optional-locks", "-C", str(client), *cmd],
                                       text=True, timeout=30).strip()
    require(git("rev-parse", "HEAD") == CLIENT and not git("status", "--porcelain"),
            f"edl-host must be clean and pinned to {CLIENT}")
    sys.path.insert(0, str(client))
    try:
        import usb.backend.libusb1
        from edlclient.Library.Connection.usblib import usb_class
        from edlclient.Library.firehose_client import firehose_client
    except ImportError as error:
        raise RuntimeError(bridge.missing_dependency(error, client)) from error

    # Check library loadability without initializing libusb or enumerating USB.
    # bridge.main initializes PyUSB with this same path only during execution.
    def library(find_library=ctypes.util.find_library):
        path = find_library("usb-1.0")
        return path if path and bridge.libusb_problem(path) is None else None
    lib = bridge.find_backend(library, args.libusb)
    print(f"edl-host {CLIENT} | {sys.executable} | libusb {lib}\nLoader SHA-256 {LOADER_SHA}")
    return dict(client=str(client), loader=str(loader.absolute()), libusb=lib)


def timed(seconds, fn, *args, **kwargs):
    signal.alarm(seconds)
    try:
        return fn(*args, **kwargs)
    finally:
        signal.alarm(0)


def session(host, work, operation):
    # Reuse the bridge's single-device check, pinned loader, UFS configuration,
    # Homebrew lookup and initial program ACK guard in one Firehose session.
    # Never dispatch a client command from a package, XML file or CLI argument.
    def timeout(*_):
        raise TimeoutError("EDL operation timed out")
    def handle(fh, request):
        signal.alarm(0)
        fh.modules = None
        require(not fh.skipresponse, "Firehose responses are mandatory")
        ident = timed(60, bridge.storage_identity, fh)
        require(ident["luns"] == 6 and re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", ident["serial"]),
                "expected a six-LUN TB710FU UFS device")
        operation(fh, ident)
        return {"identity": ident}

    # The client caches connection state in its current directory. Use a new
    # private directory, including a verified copy of the programmer.
    loader = work / LOADER
    shutil.copyfile(host["loader"], loader)
    require(sha(loader) == LOADER_SHA, "staged loader SHA-256 mismatch")
    response = work / "result.json"
    original, cwd = bridge.perform, Path.cwd()
    lock = (SCRIPTS / "install/edl_bridge.py").open("rb")
    previous = signal.signal(signal.SIGALRM, timeout)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        os.chdir(work)
        bridge.perform = handle
        # Upstream can exit with status 0 on interruption. Require the bridge
        # completion record, even when the Python process appears successful.
        try:
            timed(120, bridge.main, dict(host, loader=str(loader)), response)
        except SystemExit as error:
            raise RuntimeError(f"EDL client exited early ({error.code})") from error
        require(response.is_file() and json.loads(response.read_bytes()).get("ok") is True,
                "EDL did not confirm completion")
    finally:
        signal.signal(signal.SIGALRM, previous)
        bridge.perform = original
        lock.close()
        os.chdir(cwd)


def awake():
    if sys.platform == "darwin":
        subprocess.Popen(["/usr/bin/caffeinate", "-i", "-w", str(os.getpid())],
                         stdin=subprocess.DEVNULL)
    print("Keep AC connected, the lid open and the USB cable attached.", flush=True)


def gpt_header(block, expected):
    require(len(block) == SECTOR and block[:8] == b"EFI PART", "missing GPT header")
    size, crc = struct.unpack_from("<II", block, 12)
    require(92 <= size <= SECTOR and zlib.crc32(block[:16] + bytes(4) + block[20:size]) == crc,
            "GPT header CRC mismatch")
    current, other, first, last = struct.unpack_from("<QQQQ", block, 24)
    require(current == expected and 6 <= first <= last < max(current, other) - 4 < 2**40,
            "invalid GPT bounds")
    return other


def parse_gpts(files):
    layout, attrs = {}, {}
    for lun in range(6):
        main, backup = files[f"gpt_main{lun}.bin"], files[f"gpt_backup{lun}.bin"]
        require(len(main) == 6 * SECTOR and len(backup) == 5 * SECTOR, f"short GPT LUN {lun}")
        h, b = main[SECTOR:2*SECTOR], backup[-SECTOR:]
        end = gpt_header(h, 1)
        require(gpt_header(b, end) == 1 and b[40:72] == h[40:72] and b[80:92] == h[80:92],
                f"backup GPT disagrees on LUN {lun}")
        first, last = struct.unpack_from("<QQ", h, 40)
        offset, count, size, crc = struct.unpack_from("<QIII", h, 72)
        secondary = struct.unpack_from("<Q", b, 72)[0]
        require(offset == 2 and size == 128 and 1 <= count <= 128
                and end - 4 <= secondary and secondary * SECTOR + count * size <= end * SECTOR,
                f"unsupported GPT geometry on LUN {lun}")
        table = main[2*SECTOR:2*SECTOR + count * size]
        pos = (secondary - end + 4) * SECTOR
        require(zlib.crc32(table) == crc and table == backup[pos:pos+len(table)],
                f"GPT entries disagree or CRC failed on LUN {lun}")
        spans = []
        for i in range(0, len(table), size):
            entry = table[i:i+size]
            if not any(entry[:16]):
                continue
            name = entry[56:].decode("utf-16le").rstrip("\0")
            start, stop, flags = struct.unpack_from("<QQQ", entry, 32)
            require(name and "\0" not in name and name not in layout and first <= start <= stop <= last,
                    f"invalid or duplicate partition on LUN {lun}: {name!r}")
            spans.append((start, stop))
            layout[name] = (lun, start, stop - start + 1)
            attrs[name] = flags
        spans.sort()
        require(all(a[1] < b[0] for a, b in zip(spans, spans[1:])), f"overlap on LUN {lun}")
    for name, (lun, _, _) in RECOVERY.items():
        require(name in layout and layout[name][0] == lun, f"missing {name} on LUN {lun}")
    # Qualcomm GPT active bit 50 and unbootable bit 55. Both primary and
    # secondary table CRCs and contents have already been checked.
    active = [s for s in ("a", "b") if attrs["boot_" + s] & (1 << 50)]
    if len(active) != 1 or attrs["boot_" + active[0]] & (1 << 55):
        return layout, "unknown"
    return layout, active[0]


def read_gpts(fh):
    # At the pinned commit 'edl.py gpt' only prints success (writes disabled).
    # Read *both* copies, including the backup at the live device's last LBA.
    def read(lun, start, count):
        r = timed(60, fh.cmd_read_buffer, lun, start, count, display=False)
        require(r.resp and len(r.data) == count * SECTOR, f"GPT read failed on LUN {lun}")
        return bytes(r.data)
    files = {}
    for lun in range(6):
        main = read(lun, 0, 6)
        end = gpt_header(main[SECTOR:2*SECTOR], 1)
        files[f"gpt_main{lun}.bin"] = main
        files[f"gpt_backup{lun}.bin"] = read(lun, end - 4, 5)
    return files


def stock_build(data):
    # Read only AVB property descriptors. Padding in this 64 KiB partition
    # can contain stale data. This identifies the build, not signature trust.
    if len(data) != 16 * SECTOR or data[:4] != b"AVB0":
        return "unrecognized"
    auth, aux = struct.unpack_from(">QQ", data, 12)
    offset, size = struct.unpack_from(">QQ", data, 96)
    if 256 + auth + aux > len(data) or offset + size > aux:
        return "unrecognized"
    pos = 256 + auth + offset
    end = pos + size
    builds = []
    key = b"com.android.build.system.fingerprint"
    while pos + 16 <= end:
        tag, length = struct.unpack_from(">QQ", data, pos)
        pos += 16
        if length % 8 or pos + length > end:
            return "unrecognized"
        if tag == 0 and length >= 16:
            k, v = struct.unpack_from(">QQ", data, pos)
            value = pos + 16 + k + 1
            if k + v + 18 > length:
                return "unrecognized"
            if data[pos+16:value] == key + b"\0":
                match = re.fullmatch(rb"Lenovo/TB710FU/TB710FU:16/[^/\x00]+/(ZUI_[\d._]+_ROW):user/release-keys\x00",
                                     data[value:value+v+1])
                if not match:
                    return "unrecognized"
                builds.append(match.group(1).decode())
        pos += length
    return builds[0] if pos == end and len(builds) == 1 else "unrecognized"


def save(path, data):
    with path.open("xb") as out:
        out.write(data)
        out.flush()
        os.fsync(out.fileno())


def sums(hashes):
    return "".join(f"{hashes[name]}  {name}\n" for name in sorted(hashes)).encode()
PYTHON
}

stock_backup() {
    cat <<'PYTHON'
def backup(fh, ident, out, work):
    tables = read_gpts(fh)
    layout, slot = parse_gpts(tables)
    required = sum(layout[name][2] * SECTOR for name in RECOVERY)
    require(shutil.disk_usage(out).free >= required + CHUNK + (256 << 20),
            f"not enough space for {required:,} bytes of partition images")
    hashes = {}
    for name, data in tables.items():
        save(out / name, data)
        hashes[name] = hashlib.sha256(data).hexdigest()
    print(f"Verified both GPTs on LUNs 0–5. Active slot: {slot}", flush=True)
    for name in RECOVERY:
        lun, start, sectors = layout[name]
        filename = name + ".img"
        digest = hashlib.sha256()
        with (out / filename).open("xb") as image:
            for offset in range(0, sectors, CHUNK // SECTOR):
                count = min(CHUNK // SECTOR, sectors - offset)
                tmp = work / "read.bin"
                print(f"Read LUN {lun} {name} sectors {offset + count}/{sectors}", flush=True)
                ok = timed(300, fh.cmd_read, lun, start + offset, count, str(tmp), display=False)
                require(ok and regular(tmp) == count * SECTOR, f"failed or short read of {name}")
                block = tmp.read_bytes()
                tmp.unlink()
                actual = timed(300, bridge.digest, fh, lun, start + offset, count)
                require(hashlib.sha256(block).hexdigest() == actual, f"device SHA-256 mismatch: {name}")
                image.write(block)
                digest.update(block)
            image.flush()
            os.fsync(image.fileno())
        hashes[filename] = digest.hexdigest()
    require(timed(60, bridge.storage_identity, fh) == ident and read_gpts(fh) == tables,
            "UFS identity or GPT changed during backup")
    return hashes, slot


def main():
    p = arguments("edl-backup-stock.sh", f"Read-only TB710FU {SOURCE} recovery backup. "
                  "Keep this private. Does not include userdata or a complete device clone.")
    p.add_argument("--out", type=Path, required=True, help="new private backup directory")
    args = p.parse_args(sys.argv[3:])
    require(not os.path.lexists(args.out), f"backup directory already exists: {args.out}")
    out = args.out.absolute()
    host = preflight(args)
    print(f"{'EXECUTE' if args.execute else 'DRY RUN (no USB)'}: {SOURCE} -> {out}")
    print("Read primary + backup GPT on LUNs 0–5, then read and SHA-256 verify:")
    for name, (lun, _, sectors) in RECOVERY.items():
        print(f"  LUN {lun}  {name:18} {sectors * SECTOR:>15,} bytes (059 reference)")
    print(f"Use live GPT lengths. Save SHA256SUMS and {MANIFEST}. No flash writes or reboot.")
    if not args.execute:
        return

    awake()
    out.mkdir(mode=0o700, parents=True, exist_ok=False)
    result = {}
    def capture(fh, ident):
        result["hashes"], result["slot"] = backup(fh, ident, out, work)
        result["identity"] = ident
    with tempfile.TemporaryDirectory(prefix=".edl-", dir=out) as tmp:
        work = Path(tmp)
        session(host, work, capture)
    print("Rechecking files on disk...", flush=True)
    for name in FILES:
        require(sha(out / name) == result["hashes"][name], f"backup verification failed: {name}")
    with (out / "vbmeta_system_a.img").open("rb") as f:
        build = stock_build(f.read(16 * SECTOR + 1))
    result.update(schema=1, build=build, created_utc=datetime.datetime.now(datetime.timezone.utc).isoformat(),
                  loader_sha256=LOADER_SHA, client=CLIENT)
    # Publish the manifest last. Partial directories are never upgrade inputs.
    save(out / "SHA256SUMS", sums(result["hashes"]))
    save(out / MANIFEST, (json.dumps(result, indent=2, sort_keys=True) + "\n").encode())
    print(f"Backup complete: {out} | observed build {build} | slot {result['slot']}")
    if build == TARGET and result["slot"] == "a":
        print("Already on stock 059. Keep this backup separately and skip the stock upgrade.")
    elif build != SOURCE or result["slot"] != "a":
        sys.exit("Backup saved. STOP: expected stock 025 and active slot A before the upgrade.")
PYTHON
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    stock_launch stock_backup "$@"
fi
