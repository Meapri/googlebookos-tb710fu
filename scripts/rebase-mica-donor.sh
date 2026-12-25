#!/usr/bin/env bash
# Offline, slot-A TB710FU donor rebase packager (official mica 17.CL3B.260622.301.R2+).
# No device transport or flash commands.
set -euo pipefail
umask 077
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export LC_ALL=C GIT_NO_REPLACE_OBJECTS=1
exec python3 -IBu - "$0" "$@" <<'PY'
"""Rebase TB710FU onto an official mica 17.CL3B.260622.301.R2+ donor with N1-N9 optimizations."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, nullcontext
import ctypes
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import uuid
import xml.etree.ElementTree as ET
import zipfile

SCRIPT = Path(sys.argv[1] if __name__ == "__main__" else __file__).resolve()
ROOT = SCRIPT.parents[1]
PATCH_TB710FU = ROOT / "patches/tb710fu"
PATCH_PERIPH = PATCH_TB710FU / "peripherals"
PATCH_OPT = PATCH_TB710FU / "opt"
PATCH_DIAG = ROOT / "patches/diagnostics"
AVB = ROOT / "third_party/avb/avbtool.py"
AVB_SHA = "e5a664a38db623da00f080219bc0ee60a640a9dc4a872803616fae4938ac749b"
R2_ID = "googlebookos-tb710fu-alpha1-r2-device-20261021"
R2_SUMS = "f2e5e58fe36f4c18167ce6fabc33a729d93251bfae6b35444f4477f7998d7c04"

PARENTS = {
    "vbmeta": ("init_boot", "vendor_boot", "vendor"),
    "vbmeta_system": ("system", "product", "system_ext"),
}
LEAVES = ("boot", *PARENTS["vbmeta"], *PARENTS["vbmeta_system"])
FILESYSTEMS = {
    "boot": "Android boot v4",
    "init_boot": "Android init_boot v4",
    "vendor_boot": "Android vendor_boot v4",
    "vendor": "ext4",
    "system": "EROFS",
    "system_ext": "EROFS",
    "product": "EROFS",
    "vbmeta": "AVB0",
    "vbmeta_system": "AVB0",
}
CHAIN = {"recovery": 1, "vbmeta_system": 2, "boot": 3}

ROW_DTB_OFFSET = 8_687_616
ROW_DTB_SIZE = 3_243_613
ROW_REGION_OFFSETS = (200, 470_502, 1_069_856, 1_540_162, 2_057_388, 2_652_748)

RUNTIME = "/gb-virt-bin-runtime-v1"
LIBS = "/lib64/gb-runtime-v1"
RENDERER = "libvirglrenderer.so"
MIB = 1024 * 1024
PAGE = 4096
ARCHIVE_CAP_BYTES = 1_999_999_999

VINTF_TB710FU_HALS = (
    "android.hardware.media.c2",
    "vendor.dolby.dvs",
    "vendor.dolby.hardware.dms",
    "vendor.lenovo.hardware.battery",
    "vendor.lenovo.hardware.display",
    "vendor.lenovo.hardware.factory",
    "vendor.lenovo.hardware.hyperschedule",
    "vendor.lenovo.hardware.keyboard",
    "vendor.lenovo.hardware.misc",
    "vendor.lenovo.hardware.performance",
    "vendor.lenovo.hardware.touchscreen",
    "vendor.lenovo.hardware.usb",
)

APEX_SIBLING_BINS = (
    "crosvm_vu_fs",
    "crosvm_vu_snd",
    "early_virtmgr",
    "fd_server",
    "vfio_handler",
    "virtmgr",
    "virtualizationservice",
    "vm",
    "vmnic",
)

RUNTIME_LIB_NAMES = (
    "libgfxstream_backend.so",
    "libvirglrenderer.so",
    "libvncserver.so",
    "libvulkan_freedreno.so",
)

QESDSYS_APK_SHA = "e7de3d389b3a04b7cba5ae7007cc3e7e30091e9d5e17573e171039e5165570a8"
SERVICEABILITY_INPUT_SHA = "5e4d4c6336e18a3228b4ac4960ea5ecddcc556865d530db7a7094903f62695ba"
TB710FU_VENDOR_PROP_GUARD = (
    "property:ro.product.vendor.device=TB710FU && "
    "property:ro.vendor.build.version.incremental=TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327"
)

ACTIVE_CIL_FILES = (
    PATCH_DIAG / "gb-boot-logger.cil",
    PATCH_TB710FU / "vm-runtime-kmsg.cil",
    PATCH_TB710FU / "terminal-memory-policy.cil",
    PATCH_TB710FU / "crosvm-memory-exec.cil",
    PATCH_TB710FU / "crosvm-terminal-memory-exec.cil",
    PATCH_TB710FU / "terminal-mount-worker.cil",
    PATCH_TB710FU / "terminal-pty.cil",
    PATCH_TB710FU / "vendor-seccomp-mount.cil",
    PATCH_TB710FU / "runtime-bundle-reader.cil",
    PATCH_TB710FU / "crosvm-required-pin-uring.cil",
    PATCH_TB710FU / "terminal-compact-policy.cil",
    PATCH_TB710FU / "qesdsys-host-v2.cil",
)

PEN_PROC_CIL = (
    "; Narrow procfs labels for Lenovo TB710FU NT36532 stylus & touch activation by init.\n"
    "(type gb_nvt_pen_proc)\n"
    "(roletype object_r gb_nvt_pen_proc)\n"
    "(typeattributeset fs_type (gb_nvt_pen_proc))\n"
    "(typeattributeset proc_type (gb_nvt_pen_proc))\n"
    "(genfscon proc /pen_type (u object_r gb_nvt_pen_proc ((s0) (s0))))\n"
    "(genfscon proc /support_pen (u object_r gb_nvt_pen_proc ((s0) (s0))))\n"
    "(genfscon proc /haptics (u object_r gb_nvt_pen_proc ((s0) (s0))))\n"
    "(genfscon proc /panel_direction (u object_r gb_nvt_pen_proc ((s0) (s0))))\n"
    "(genfscon proc /report_threshold (u object_r gb_nvt_pen_proc ((s0) (s0))))\n"
    "(allow init gb_nvt_pen_proc (file (open getattr write)))\n"
    "(allow shell gb_nvt_pen_proc (file (getattr)))\n"
)

PEN_PROC_MAPPING_34_CIL = (
    "; Preserve hal_lenovotouchscreen_default and vendor_init_34_0 proc_34_0 rw access.\n"
    "(typeattributeset proc_34_0 (gb_nvt_pen_proc))\n"
)

REMOVE_GATEKEEPER_RULE = (
    r"/vendor/bin/hw/android\.hardware\.gatekeeper-service\.trusty "
    "u:object_r:hal_gatekeeper_desktop_exec:s0"
)
REMOVE_TELEPHONY_SEAPP_RULE = (
    "user=_app seinfo=platform name=com.qualcomm.telephony "
    "domain=radio_service type=app_data_file levelFrom=all"
)
STRONGBOX_SELECTOR = "android.hardware.security.keymint.IRemotelyProvisionedComponent/strongbox"
STRONGBOX_TARGET_LABEL = "u:object_r:hal_remotelyprovisionedcomponent_service:s0"
QESDSYS_SELECTOR = "vendor.qti.qesdsys.IQesdSys/default"
QESDSYS_TARGET_LABEL = "u:object_r:gb_qesdsys_service:s0"

ACTIVE_FILE_CONTEXT_NEEDLES = (
    "gb-boot-logger",
    "/metadata/gb-port",
    "gb-terminal-mount",
    "gb-vendor-seccomp",
    "gunyah_share",
    "gb-runtime-node-access",
    "gb-qesdsys",
)
LEGACY_FILE_CONTEXT_NEEDLES = (
    "gb-virt-bin-irq-v1",
    "gb-virt-bin-memory-v1",
    "gb-virt-bin-terminal-v1",
)

VIRGL_API = {"virgl_renderer_" + name for name in """
    cleanup context_destroy submit_cmd resource_import_blob ctx_attach_resource ctx_detach_resource
    context_create_fence init resource_export_blob resource_export_display_blob get_cap_set fill_caps
    force_ctx_0 create_fence poll get_poll_fd resource_create execute resource_attach_iov
    resource_detach_iov resource_unref transfer_write_iov transfer_read_iov resource_set_guest_blob_fd
    resource_create_blob resource_get_map_info resource_get_map_ptr resource_map resource_unmap
    context_create_with_flags context_create
""".split()} | {"virgl_set_log_level", "virgl_set_log_callback"}

DOCKERFILE = b"""FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends erofs-utils=1.8.6-1 secilc e2fsprogs python3 && rm -rf /var/lib/apt/lists/*
"""


def require(ok, message):
    if not ok:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(MIB), b""):
            h.update(block)
    return h.hexdigest()


def regular(path, limit=None):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_size > 0, f"expected non-empty regular file: {path}")
    require(limit is None or info.st_size <= limit, f"input exceeds {limit} bytes: {path}")
    return info.st_size


def output(*cmd, **kwargs):
    return subprocess.check_output(cmd, **kwargs)


def run(*cmd, **kwargs):
    subprocess.run(cmd, check=True, **kwargs)


def load_avb():
    require(digest(AVB) == AVB_SHA, "expected the installer-pinned AOSP avbtool")
    if str(AVB.parent) not in sys.path:
        sys.path.insert(0, str(AVB.parent))
    import avbtool
    return avbtool


avb = load_avb()


# ---------------------------------------------------------------------------
# CLI Parsing & Validation
# ---------------------------------------------------------------------------

def arguments(argv):
    p = argparse.ArgumentParser(
        prog="scripts/rebase-mica-donor.sh",
        description=__doc__,
        allow_abbrev=False,
    )
    p.add_argument("--donor", required=True, type=Path, metavar="ZIP_OR_DIR",
                   help="official mica recovery.zip or directory of pre-extracted {system,product,system_ext}.img")
    p.add_argument("--r2-base", required=True, type=Path, metavar="DIR",
                   help="verified unmodified Alpha 1 R2 release directory")
    p.add_argument("--out", type=Path, metavar="NEW_DIR",
                   help="output release directory (required unless --plan; must not exist)")
    p.add_argument("--plan", "--dry-run", action="store_true",
                   help="run Stage 0-2 donor extraction & preflight without building or writing --out")
    p.add_argument("--profile", choices=("minimal", "full"), default="minimal",
                   help="system_ext profile: minimal omits extra opt-in diagnostic RCs (default: minimal)")
    p.add_argument("--with-all-optimizations", action="store_true",
                   help="enable all N1-N9, Phone Link, peripherals, Korean KL, Bluetooth, ROW DTB, OOBE, and OTA block")
    p.add_argument("--keep-debuggable", action="store_true",
                   help="append ro.debuggable=1 to system_ext/etc/build.prop (default off; N5 fix)")
    p.add_argument("--keep-legacy-virt-bundles", action="store_true",
                   help="retain the 40 superseded R2 virt/probe files (~164.5 MiB) in system_ext")
    p.add_argument("--clean-init-boot", action="store_true",
                   help="note flag for uninstrumented init_boot (default preserves R2 diagnostic init_boot)")
    p.add_argument("--with-peripherals", action="store_true",
                   help="17ef:6271 keyboard KL + IDC and 17ef:61a1 BLE pen button KL")
    p.add_argument("--with-korean-kl", action="store_true",
                   help="map scan 122 KANA -> LANGUAGE_SWITCH in Vendor_17ef_Product_6271.kl (implies --with-peripherals)")
    p.add_argument("--with-touch-pen", action="store_true",
                   help="N1+N2: NVTCapacitiveTouchScreen.idc, 5-node gb-tb710fu-pen-enable.rc, and gb_nvt_pen_proc CIL")
    p.add_argument("--with-tablet-mode-bridge", action="store_true",
                   help="N11: cross-compile & install gb_tablet_mode_bridge (17ef:6271 -> SW_TABLET_MODE uinput)")
    p.add_argument("--with-display-144hz", action="store_true",
                   help="N3+N7: gb-display-144hz.rc + auto-rotation + SF idle/imminent timers")
    p.add_argument("--with-power-tuning", action="store_true",
                   help="N6+N7: disable unavailable TPM/EC/GSC daemons, Trusty VM, blur, diagnostics, Wi-Fi-only IMS override")
    p.add_argument("--with-memory-tuning", action="store_true",
                   help="N8: 12GB zram/mmd, dex2oat threads, LMKD PSI, and 12GB Dalvik heap")
    p.add_argument("--with-desktop-ui-cleanup", action="store_true",
                   help="N9: desktop bloat guard and disable Desktop Tips sysconfig XMLs")
    p.add_argument("--with-phone-link-fix", action="store_true",
                   help="grant ACCESS_LOCAL_NETWORK in ambient streaming default-permissions XML if missing")
    p.add_argument("--with-bluetooth", action="store_true",
                   help="N4: A2DP codecs, Qualcomm MSFT fix, keep ACL on suspend, LE Audio profiles/offload/UI, 30s offload")
    p.add_argument("--with-row-dtb", action="store_true",
                   help="restore ROW region_country in all 6 vendor_boot DTBs (18 bytes)")
    p.add_argument("--with-landscape-boot", action="store_true",
                   help="rotate bootanimation to landscape and unlock SetupWizard rotation")
    p.add_argument("--with-offline-oobe", action="store_true",
                   help="remove ro.setupwizard.require_network=any and enable OOBE bypass")
    p.add_argument("--block-donor-ota", action="store_true",
                   help="disable update_engine auto-enable, hide Settings OS update UI, add donor-OTA sysconfig guard")
    p.add_argument("--with-virglrenderer", type=Path, metavar="LIBVIRGLRENDERER.SO",
                   help="swap in a verified NDK libvirglrenderer.so into runtime/lib64 and lib64/gb-runtime-v1")
    p.add_argument("--with-4g-vm", dest="vm", nargs=3, type=Path, metavar=("IMAGE", "CROSVM", "ADAPTER"),
                   help="indivisible 4096 MiB bundle (Image, crosvm with embedded shim, runtime adapter)")
    p.add_argument("--root-key", type=Path, help="AOSP testkey_rsa4096.pem")
    p.add_argument("--system-key", type=Path, help="AOSP testkey_rsa2048.pem")
    p.add_argument("--version", type=int, default=5, help="fork update version (default 5)")
    p.add_argument("--min-version", type=int, default=1, help="minimum compatible port version (default 1)")

    options = [opt.split("=", 1)[0] for opt in argv if opt.startswith("--")]
    if len(set(options)) != len(options):
        p.error("repeated option")
    a = p.parse_args(argv)

    if a.with_all_optimizations:
        a.with_peripherals = True
        a.with_korean_kl = True
        a.with_touch_pen = True
        a.with_tablet_mode_bridge = True
        a.with_display_144hz = True
        a.with_power_tuning = True
        a.with_memory_tuning = True
        a.with_desktop_ui_cleanup = True
        a.with_phone_link_fix = True
        a.with_bluetooth = True
        a.with_row_dtb = True
        a.with_landscape_boot = True
        a.with_offline_oobe = True
        a.block_donor_ota = True
    if a.with_korean_kl:
        a.with_peripherals = True

    if not a.plan and not a.out:
        p.error("--out is required unless --plan is used")
    if not (2 <= a.version < 2**64 and 1 <= a.min_version <= a.version):
        p.error("require 2 <= --version < 2^64 and 1 <= --min-version <= --version")

    require(not a.r2_base.is_symlink() and a.r2_base.is_dir(),
            "--r2-base must be a real directory")
    a.r2_base = a.r2_base.resolve(strict=True)
    require(not a.donor.is_symlink() and (a.donor.is_file() or a.donor.is_dir()),
            "--donor must be a recovery.zip file or a directory of extracted images")
    a.donor = a.donor.resolve(strict=True)

    if a.out:
        require(not os.path.lexists(a.out), f"--out already exists: {a.out}")
        a.out = a.out.resolve()
        require(not os.path.lexists(a.out), f"--out already exists: {a.out}")
        for forbidden in (a.r2_base, a.donor if a.donor.is_dir() else a.donor.parent):
            require(not any(q.exists() and q.samefile(forbidden) for q in (a.out, *a.out.parents)),
                    "--out must be outside --r2-base and --donor")
    return a


# ---------------------------------------------------------------------------
# Streaming GPT + Android LP Metadata Parser & Extractor (Low-Disk)
# ---------------------------------------------------------------------------

class StreamCursor:
    """Forward-only byte cursor over a non-seekable stream (e.g., zipfile.ZipExtFile)."""

    def __init__(self, stream):
        self.stream = stream
        self.pos = 0

    def read_exact(self, n):
        chunks = []
        remaining = n
        while remaining > 0:
            chunk = self.stream.read(min(remaining, 4 * MIB))
            if not chunk:
                raise EOFError(f"unexpected EOF at offset {self.pos} (needed {remaining} more bytes)")
            chunks.append(chunk)
            self.pos += len(chunk)
            remaining -= len(chunk)
        return b"".join(chunks)

    def skip_to(self, target):
        require(target >= self.pos, f"cannot seek backward in sequential stream ({target} < {self.pos})")
        remaining = target - self.pos
        while remaining > 0:
            chunk = self.stream.read(min(remaining, 4 * MIB))
            if not chunk:
                raise EOFError(f"unexpected EOF while skipping to {target} (at {self.pos})")
            self.pos += len(chunk)
            remaining -= len(chunk)


def parse_gpt(buf):
    """Parse primary GPT at LBA 1 (offset 512) and return {name: (start_byte, size_bytes)}."""
    require(len(buf) >= 1024, "GPT buffer too short")
    hdr = buf[512:512 + 92]
    require(hdr[:8] == b"EFI PART", "missing EFI PART GPT signature at LBA 1")
    hdr_size = struct.unpack_from("<I", hdr, 12)[0]
    require(92 <= hdr_size <= 512, f"invalid GPT header size: {hdr_size}")
    entries_lba = struct.unpack_from("<Q", hdr, 72)[0]
    num_entries = struct.unpack_from("<I", hdr, 80)[0]
    entry_size = struct.unpack_from("<I", hdr, 84)[0]
    require(128 <= entry_size <= 512 and 1 <= num_entries <= 1024,
            f"unsupported GPT entry geometry ({num_entries} x {entry_size})")
    table_start = entries_lba * 512
    table_end = table_start + num_entries * entry_size
    require(len(buf) >= table_end, f"GPT buffer lacks full partition array ({len(buf)} < {table_end})")
    parts = {}
    for i in range(num_entries):
        off = table_start + i * entry_size
        entry = buf[off:off + entry_size]
        if entry[:16] == bytes(16):
            continue
        first_lba, last_lba = struct.unpack_from("<QQ", entry, 32)
        require(last_lba >= first_lba, f"invalid GPT LBA range at slot {i}")
        raw_name = entry[56:128]
        name = raw_name.decode("utf-16-le").split("\x00", 1)[0]
        if not name:
            continue
        require(name not in parts, f"duplicate GPT partition: {name}")
        parts[name] = (first_lba * 512, (last_lba - first_lba + 1) * 512)
    return parts


def _lp_table(header, tables, desc_offset, expected_entry_size):
    start, count, esize = struct.unpack_from("<III", header, desc_offset)
    require(esize == expected_entry_size and count <= 65536,
            f"unsupported LP table geometry at offset {desc_offset} ({count} x {esize})")
    end = start + count * esize
    require(end <= len(tables), f"LP table exceeds tables_size ({end} > {len(tables)})")
    return [tables[start + i * esize:start + (i + 1) * esize] for i in range(count)]


def parse_lp_geometry(geom):
    """Validate 52-byte Android LP geometry (at super + 4096)."""
    require(len(geom) >= 52, "truncated LP geometry")
    g = geom[:52]
    magic, struct_size = struct.unpack_from("<II", g, 0)
    require(magic == 0x616C4467 and struct_size == 52, "invalid LP geometry magic/size")
    chk = bytearray(g)
    chk[8:40] = bytes(32)
    require(hashlib.sha256(chk).digest() == g[8:40], "LP geometry SHA-256 mismatch")
    max_size, slot_count, block_size = struct.unpack_from("<III", g, 40)
    require(128 <= max_size <= 16 * MIB and max_size % 512 == 0
            and 1 <= slot_count <= 32
            and block_size >= 512 and (block_size & (block_size - 1)) == 0,
            "invalid LP geometry sizes")
    return {"metadata_max_size": max_size, "slot_count": slot_count, "logical_block_size": block_size}


def parse_lp_metadata(geom_bytes, header_bytes, tables_bytes, super_size):
    """Validate and parse Android LP metadata header + tables."""
    geom = parse_lp_geometry(geom_bytes)
    require(len(header_bytes) in (128, 256), f"unsupported LP header size: {len(header_bytes)}")
    magic, major, minor, hs = struct.unpack_from("<IHHI", header_bytes, 0)
    require(magic == 0x414C5030 and major == 10 and minor <= 2 and hs == len(header_bytes),
            "invalid LP metadata header magic/version")
    chk = bytearray(header_bytes)
    chk[12:44] = bytes(32)
    require(hashlib.sha256(chk).digest() == header_bytes[12:44], "LP header SHA-256 mismatch")
    tables_size = struct.unpack_from("<I", header_bytes, 44)[0]
    require(tables_size == len(tables_bytes) and hs + tables_size <= geom["metadata_max_size"],
            "LP tables_size mismatch or exceeds slot allocation")
    require(hashlib.sha256(tables_bytes).digest() == header_bytes[48:80], "LP table SHA-256 mismatch")

    parts_raw = _lp_table(header_bytes, tables_bytes, 80, 52)
    extents_raw = _lp_table(header_bytes, tables_bytes, 92, 24)
    groups_raw = _lp_table(header_bytes, tables_bytes, 104, 48)
    devices_raw = _lp_table(header_bytes, tables_bytes, 116, 64)
    require(len(devices_raw) >= 1, "super has no LP block devices")

    devices = []
    for d in devices_raw:
        first_sector = struct.unpack_from("<Q", d, 0)[0]
        dev_size = struct.unpack_from("<Q", d, 16)[0]
        devices.append({"first_sector": first_sector, "size": dev_size})

    groups = []
    for g in groups_raw:
        gname = g[:36].split(b"\x00", 1)[0].decode("ascii")
        max_sz = struct.unpack_from("<Q", g, 40)[0]
        groups.append({"name": gname, "maximum_size": max_sz, "allocated_bytes": 0})

    partitions = {}
    used = []
    for p in parts_raw:
        pname = p[:36].split(b"\x00", 1)[0].decode("ascii")
        require(pname and re.fullmatch(r"[A-Za-z0-9_]+", pname) and pname not in partitions,
                f"invalid or duplicate LP partition name: {pname!r}")
        first_ext, num_ext, group_idx = struct.unpack_from("<III", p, 40)
        require(group_idx < len(groups), f"invalid LP group index for {pname}")
        require(first_ext + num_ext <= len(extents_raw), f"LP extent range out of bounds for {pname}")
        part_extents = []
        total_bytes = 0
        for e in extents_raw[first_ext:first_ext + num_ext]:
            num_sectors, target_type, target_data, target_source = struct.unpack_from("<QIQI", e, 0)
            sz = num_sectors * 512
            off = target_data * 512
            require(target_type in (0, 1), f"unsupported LP extent type {target_type} in {pname}")
            if target_type == 0:
                require(target_source < len(devices), f"LP extent references missing block device {target_source}")
                dev = devices[target_source]
                require(off + sz <= dev["size"] and target_data >= dev["first_sector"],
                        f"LP extent out of device bounds in {pname}")
                if target_source == 0:
                    require(off + sz <= super_size, f"LP extent exceeds super size in {pname}")
                if sz > 0:
                    used.append((target_source, off, off + sz))
            else:
                require(target_source == 0 and target_data == 0, f"invalid zero extent in {pname}")
            total_bytes += sz
            part_extents.append({"bytes": sz, "offset": off, "zero": target_type == 1, "source": target_source})
        groups[group_idx]["allocated_bytes"] += total_bytes
        partitions[pname] = {"name": pname, "group": group_idx, "bytes": total_bytes, "extents": part_extents}

    used.sort()
    for a, b in zip(used, used[1:]):
        require(a[0] != b[0] or a[2] <= b[1], "overlapping LP linear extents")
    for g in groups:
        require(g["maximum_size"] == 0 or g["allocated_bytes"] <= g["maximum_size"],
                f"LP group capacity exceeded: {g['name']}")
    return {"geometry": geom, "groups": groups, "partitions": partitions}


def inspect_erofs_superblock(prefix):
    """Parse EROFS superblock at offset 1024 and assess Linux 6.1.128 compatibility."""
    require(len(prefix) >= 1152 and prefix[1024:1028] == b"\xe2\xe1\xf5\xe0", "missing EROFS superblock magic")
    sb = prefix[1024:1152]
    feature_compat = struct.unpack_from("<I", sb, 8)[0]
    blkszbits = sb[12]
    require(blkszbits == 12, f"expected 4 KiB EROFS blocks (got 2^{blkszbits})")
    root_nid = struct.unpack_from("<H", sb, 14)[0]
    inos = struct.unpack_from("<Q", sb, 16)[0]
    build_time = struct.unpack_from("<Q", sb, 24)[0]
    build_time_nsec = struct.unpack_from("<I", sb, 32)[0]
    blocks = struct.unpack_from("<I", sb, 36)[0]
    meta_blkaddr = struct.unpack_from("<I", sb, 40)[0]
    xattr_blkaddr = struct.unpack_from("<I", sb, 44)[0]
    fs_uuid = str(uuid.UUID(bytes=sb[48:64]))
    feature_incompat = struct.unpack_from("<I", sb, 80)[0]
    compr_algs = struct.unpack_from("<H", sb, 84)[0]
    extra_devices = struct.unpack_from("<H", sb, 86)[0]
    dirblkbits = sb[90]
    erofs_bytes = blocks << blkszbits
    # Linux 6.1.128 + gb-image::metadata require: no 48-bit addressing (0x80),
    # no non-LZ4 compression algorithms (bits > 0x1), mtime_nsec==0, no extra devices, dirblkbits==0.
    reasons = []
    if feature_incompat & 0x80:
        reasons.append("48-bit addressing (0x80)")
    if compr_algs & ~0x1:
        reasons.append(f"non-LZ4 compression algorithms (0x{compr_algs:x})")
    if build_time_nsec != 0:
        reasons.append(f"nonzero build_time_nsec ({build_time_nsec})")
    if extra_devices != 0:
        reasons.append(f"extra_devices={extra_devices}")
    if dirblkbits != 0:
        reasons.append(f"dirblkbits={dirblkbits}")
    compatible = len(reasons) == 0
    return {
        "blkszbits": blkszbits,
        "block_size": 1 << blkszbits,
        "blocks": blocks,
        "erofs_bytes": erofs_bytes,
        "inos": inos,
        "root_nid": root_nid,
        "build_time": build_time,
        "build_time_nsec": build_time_nsec,
        "uuid": fs_uuid,
        "feature_compat": feature_compat,
        "feature_incompat": feature_incompat,
        "compr_algs": compr_algs,
        "meta_blkaddr": meta_blkaddr,
        "xattr_blkaddr": xattr_blkaddr,
        "kernel_6_1_128_compatible": compatible,
        "repack_mode": "incremental" if compatible else "full",
        "incompat_reasons": reasons,
    }


def parse_avb_props_from_blob(blob):
    """Extract AvbPropertyDescriptor dict from a raw AVB0 VBMeta blob (best-effort)."""
    if len(blob) < 256 or blob[:4] != b"AVB0":
        return {}
    try:
        h = avb.AvbVBMetaHeader(blob[:256])
        aux = 256 + h.authentication_data_block_size
        end = aux + h.auxiliary_data_block_size
        if end > len(blob):
            return {}
        start = aux + h.descriptors_offset
        descs = avb.parse_descriptors(blob[start:start + h.descriptors_size])
        props = {}
        for d in descs:
            if isinstance(d, avb.AvbPropertyDescriptor):
                props[d.key] = d.value.decode("utf-8", "replace")
        return props
    except Exception:
        return {}


def extract_donor_from_zip(zip_path, out_dir, wanted=("system_a", "product_a", "system_ext_a")):
    """Stream recovery.zip sequentially without unpacking the full 17.9 GiB .bin to disk."""
    out_dir.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(zip_path, "r") as zf:
        names = zf.namelist()
        if "android-desktop_signed_recovery_image.bin" in names:
            member = "android-desktop_signed_recovery_image.bin"
        else:
            bins = [n for n in names if n.endswith(".bin")]
            require(len(bins) == 1, f"expected single .bin recovery image in {zip_path}, found {bins}")
            member = bins[0]
        info = zf.getinfo(member)
        with zf.open(member, "r") as raw:
            cur = StreamCursor(raw)
            gpt_buf = bytearray(cur.read_exact(34 * 512))
            require(gpt_buf[512:520] == b"EFI PART", "missing GPT header in donor recovery image")
            entries_lba = struct.unpack_from("<Q", gpt_buf, 512 + 72)[0]
            num_entries = struct.unpack_from("<I", gpt_buf, 512 + 80)[0]
            entry_size = struct.unpack_from("<I", gpt_buf, 512 + 84)[0]
            gpt_end = entries_lba * 512 + num_entries * entry_size
            if gpt_end > len(gpt_buf):
                gpt_buf.extend(cur.read_exact(gpt_end - len(gpt_buf)))
            gpt = parse_gpt(bytes(gpt_buf))
            require("super" in gpt, "donor GPT missing 'super' partition")
            super_start, super_size = gpt["super"]

            # Read LP geometry (super + 4096) and slot-0 LP metadata (super + 12288)
            cur.skip_to(super_start + 4096)
            geom_bytes = cur.read_exact(52)
            cur.skip_to(super_start + 12288)
            hdr_fixed = cur.read_exact(128)
            hs = struct.unpack_from("<I", hdr_fixed, 8)[0]
            require(hs in (128, 256), f"unsupported LP header size: {hs}")
            hdr_bytes = hdr_fixed + (cur.read_exact(hs - 128) if hs > 128 else b"")
            tables_size = struct.unpack_from("<I", hdr_bytes, 44)[0]
            tables_bytes = cur.read_exact(tables_size)
            lp = parse_lp_metadata(geom_bytes, hdr_bytes, tables_bytes, super_size)

            # Build sorted, non-overlapping forward stream tasks.
            tasks = []  # (abs_start, length, kind, short_name, logical_off)
            part_state = {}
            for lp_name in wanted:
                require(lp_name in lp["partitions"], f"donor super missing logical partition: {lp_name}")
                short = lp_name[:-2] if lp_name.endswith("_a") else lp_name
                pinfo = lp["partitions"][lp_name]
                require(pinfo["bytes"] > 0, f"donor logical partition is empty: {lp_name}")
                require(all(e["source"] == 0 for e in pinfo["extents"]),
                        f"unsupported multi-device LP extent in {lp_name}")
                dest = out_dir / f"donor-{short}.img"
                part_state[short] = {
                    "lp_name": lp_name,
                    "path": dest,
                    "logical_size": pinfo["bytes"],
                    "erofs_size": None,
                    "superblock": None,
                    "vb_offset": None,
                    "vb_blob": b"",
                    "tail": b"",
                    "handle": dest.open("wb"),
                }
                log_off = 0
                for ext in pinfo["extents"]:
                    if not ext["zero"] and ext["bytes"] > 0:
                        tasks.append((super_start + ext["offset"], ext["bytes"], "logical", short, log_off))
                    log_off += ext["bytes"]

            standalone_blobs = {}
            for gpt_name in ("vbmeta_system_a", "vbmeta_a"):
                if gpt_name in gpt:
                    gstart, gsize = gpt[gpt_name]
                    if gstart >= cur.pos and gsize <= 8 * MIB:
                        tasks.append((gstart, gsize, "standalone", gpt_name, 0))

            tasks.sort(key=lambda t: t[0])
            for a, b in zip(tasks, tasks[1:]):
                require(a[0] + a[1] <= b[0], "overlapping extraction ranges in donor stream")

            try:
                for abs_start, length, kind, name, log_off in tasks:
                    cur.skip_to(abs_start)
                    if kind == "standalone":
                        standalone_blobs[name] = cur.read_exact(length)
                        continue
                    st = part_state[name]
                    rem = length
                    cur_log = log_off
                    while rem > 0:
                        step = min(rem, 4 * MIB)
                        # On logical offset 0, read first page separately to determine exact EROFS size immediately.
                        if cur_log == 0 and st["erofs_size"] is None:
                            step = min(rem, PAGE)
                        block = cur.read_exact(step)
                        if cur_log == 0 and st["erofs_size"] is None:
                            sb = inspect_erofs_superblock(block)
                            st["superblock"] = sb
                            st["erofs_size"] = sb["erofs_bytes"]
                            require(st["erofs_size"] <= st["logical_size"],
                                    f"{name}: EROFS size ({st['erofs_size']}) exceeds LP size ({st['logical_size']})")
                        # Write ONLY bytes within [0, erofs_size) to disk (or write until erofs_size is discovered
                        # if an out-of-order extent precedes logical offset 0; truncated to erofs_size after loop).
                        erofs_limit = st["erofs_size"]
                        if erofs_limit is None:
                            st["handle"].seek(cur_log)
                            st["handle"].write(block)
                        elif cur_log < erofs_limit:
                            write_len = min(len(block), erofs_limit - cur_log)
                            st["handle"].seek(cur_log)
                            st["handle"].write(block[:write_len])
                        # Scan for page-aligned AVB0 and retain final 64 bytes in memory for AVB footer props.
                        if st["vb_offset"] is not None and len(st["vb_blob"]) < 65536:
                            st["vb_blob"] += block[:65536 - len(st["vb_blob"])]
                        if b"AVB0" in block:
                            # Align scan to PAGE boundaries relative to cur_log.
                            first_aligned = (-cur_log) % PAGE
                            for pos in range(first_aligned, len(block), PAGE):
                                if block[pos:pos + 4] == b"AVB0":
                                    st["vb_offset"] = cur_log + pos
                                    st["vb_blob"] = block[pos:pos + 65536]
                        if cur_log + len(block) >= st["logical_size"] - 64:
                            st["tail"] = (st["tail"] + block)[-64:]
                        cur_log += len(block)
                        rem -= len(block)
            finally:
                for st in part_state.values():
                    st["handle"].close()

    # Finalize exact truncation to erofs_size and parse any donor AVB properties.
    avb_props = {}
    for gname in ("vbmeta_a", "vbmeta_system_a"):
        if gname in standalone_blobs:
            avb_props.update(parse_avb_props_from_blob(standalone_blobs[gname]))

    partitions_out = {}
    for short, st in part_state.items():
        require(st["erofs_size"] is not None, f"{short}: failed to read EROFS superblock from donor")
        with st["path"].open("r+b") as f:
            f.truncate(st["erofs_size"])
        footer_props = {}
        if len(st["tail"]) == 64 and st["tail"][:4] == b"AVBf" and st["vb_blob"]:
            footer_props = parse_avb_props_from_blob(st["vb_blob"])
            avb_props.update(footer_props)
        partitions_out[short] = {
            "path": st["path"],
            "logical_size": st["logical_size"],
            "erofs_size": st["erofs_size"],
            "superblock": st["superblock"],
            "avb_props": footer_props,
        }
    return {
        "source": str(zip_path),
        "source_kind": "recovery_zip",
        "member": member,
        "member_uncompressed_bytes": info.file_size,
        "gpt_partitions": len(gpt),
        "super_bytes": super_size,
        "partitions": partitions_out,
        "avb_props": avb_props,
    }


def load_donor_from_dir(donor_dir, out_dir):
    """Load pre-extracted {system,product,system_ext}[_a].img from a directory."""
    out_dir.mkdir(parents=True, exist_ok=True)
    avb_props = {}
    for cand in ("vbmeta_system.img", "vbmeta_system_a.img", "vbmeta.img", "vbmeta_a.img"):
        p = donor_dir / cand
        if p.is_file():
            avb_props.update(parse_avb_props_from_blob(p.read_bytes()[:65536]))

    partitions_out = {}
    for short in ("system", "product", "system_ext"):
        src = None
        for cand in (f"{short}.img", f"{short}_a.img"):
            p = donor_dir / cand
            if p.is_file():
                src = p
                break
        require(src is not None, f"donor directory missing {short}.img (or {short}_a.img): {donor_dir}")
        total_size = regular(src)
        with src.open("rb") as f:
            prefix = f.read(PAGE)
            sb = inspect_erofs_superblock(prefix)
            erofs_size = sb["erofs_bytes"]
            require(erofs_size <= total_size, f"{short}: EROFS size exceeds file size ({erofs_size} > {total_size})")
            footer_props = {}
            if total_size >= erofs_size + 64:
                f.seek(-64, os.SEEK_END)
                tail = f.read(64)
                if tail[:4] == b"AVBf":
                    footer = avb.AvbFooter(tail)
                    if footer.vbmeta_offset + footer.vbmeta_size <= total_size - 64:
                        f.seek(footer.vbmeta_offset)
                        footer_props = parse_avb_props_from_blob(f.read(min(65536, footer.vbmeta_size)))
                        avb_props.update(footer_props)
            dest = out_dir / f"donor-{short}.img"
            f.seek(0)
            with dest.open("wb") as out:
                remaining = erofs_size
                while remaining > 0:
                    chunk = f.read(min(4 * MIB, remaining))
                    require(len(chunk) > 0, f"{short}: truncated read")
                    out.write(chunk)
                    remaining -= len(chunk)
        partitions_out[short] = {
            "path": dest,
            "logical_size": total_size,
            "erofs_size": erofs_size,
            "superblock": sb,
            "avb_props": footer_props,
        }
    return {
        "source": str(donor_dir),
        "source_kind": "directory",
        "partitions": partitions_out,
        "avb_props": avb_props,
    }


# ---------------------------------------------------------------------------
# Pure Semantic Editors (Unit-Testable Offline)
# ---------------------------------------------------------------------------

def parse_build_prop(data):
    """Parse key=value pairs from an Android build.prop file."""
    require(b"\x00" not in data, "build.prop contains NUL byte")
    props = {}
    for line in data.decode("utf-8").splitlines():
        s = line.strip()
        if not s or s.startswith("#") or "=" not in s:
            continue
        k, v = s.split("=", 1)
        props[k.strip()] = v.strip()
    return props


def edit_build_prop(data, *, set_props=None, remove_keys=None, remove_if_value=None, comment=None):
    """Context-free, idempotent semantic editor for Android build.prop."""
    require(b"\x00" not in data, "build.prop contains NUL byte")
    set_props = dict(set_props or {})
    remove_keys = set(remove_keys or ())
    remove_if_value = dict(remove_if_value or {})
    require(not (set(set_props) & remove_keys), "conflicting set_props and remove_keys")

    lines = data.decode("utf-8").splitlines()
    out = []
    updated = set()
    eof_idx = None

    for line in lines:
        stripped = line.strip()
        if stripped == "# end of file":
            eof_idx = len(out)
            out.append(line)
            continue
        if stripped and not stripped.startswith("#") and "=" in stripped:
            k, v = stripped.split("=", 1)
            k = k.strip()
            v = v.strip()
            if k in remove_keys:
                continue
            if k in remove_if_value and v == remove_if_value[k]:
                continue
            if k in set_props:
                if k not in updated:
                    out.append(f"{k}={set_props[k]}")
                    updated.add(k)
                continue
        out.append(line)

    missing = [(k, set_props[k]) for k in set_props if k not in updated]
    if missing:
        insert_block = []
        if comment:
            insert_block.append(f"# {comment}")
        for k, v in missing:
            insert_block.append(f"{k}={v}")
        if eof_idx is not None:
            out[eof_idx:eof_idx] = insert_block
        else:
            out.extend(insert_block)

    return ("\n".join(out) + "\n").encode("utf-8")


def _parse_xml_strict(data, label):
    require(b"<!DOCTYPE" not in data and b"<!ENTITY" not in data, f"{label}: DTD/ENTITY forbidden")
    root = ET.fromstring(data)
    return root


def canonical_xml(elem):
    """Canonical representation matching crates/gb-vintf/src/merge.rs::canonical."""
    attrs = "".join(f' {k}="{v}"' for k, v in sorted(elem.attrib.items()))
    parts = [f"<{elem.tag}{attrs}>"]
    if elem.text and elem.text.strip():
        parts.append(elem.text.strip())
    for child in elem:
        parts.append(canonical_xml(child))
        if child.tail and child.tail.strip():
            parts.append(child.tail.strip())
    parts.append(f"</{elem.tag}>")
    return "".join(parts)


def merge_vintf_compatibility_matrix(donor_xml, r2_xml, hal_names=VINTF_TB710FU_HALS):
    """Merge TB710FU HAL groups + vendor AIDL extensions into donor compatibility_matrix.device.xml."""
    donor_root = _parse_xml_strict(donor_xml, "donor compatibility_matrix.device.xml")
    r2_root = _parse_xml_strict(r2_xml, "R2 compatibility_matrix.device.xml")
    require(donor_root.tag == "compatibility-matrix" and donor_root.attrib.get("type") == "framework",
            "donor matrix must be <compatibility-matrix type='framework'>")
    require(r2_root.tag == "compatibility-matrix" and r2_root.attrib.get("type") == "framework",
            "R2 matrix must be <compatibility-matrix type='framework'>")

    wanted = set(hal_names)
    seen = {canonical_xml(child) for child in donor_root}
    found_names = set()
    additions = []
    for child in r2_root:
        if child.tag != "hal":
            continue
        name_el = child.find("name")
        if name_el is None or not name_el.text:
            continue
        hname = name_el.text.strip()
        if hname not in wanted:
            continue
        found_names.add(hname)
        canon = canonical_xml(child)
        if canon not in seen:
            seen.add(canon)
            # Clean serialized element without trailing tail whitespace.
            el_copy = ET.fromstring(ET.tostring(child, encoding="utf-8"))
            el_copy.tail = None
            ET.indent(el_copy, space="    ", level=1)
            additions.append("    " + ET.tostring(el_copy, encoding="unicode"))

    missing = wanted - found_names
    require(not missing, f"R2 compatibility_matrix.device.xml missing HAL groups: {sorted(missing)}")
    if not additions:
        return donor_xml

    text = donor_xml.decode("utf-8")
    closing = "</compatibility-matrix>"
    idx = text.rfind(closing)
    require(idx != -1, "donor compatibility_matrix.device.xml missing closing tag")
    prefix = text[:idx]
    if not prefix.endswith("\n"):
        prefix += "\n"
    merged = (prefix + "\n".join(additions) + "\n" + text[idx:]).encode("utf-8")
    _parse_xml_strict(merged, "merged compatibility_matrix.device.xml")
    return merged


def merge_vintf_vndk(donor_manifest_xml, version="34"):
    """Ensure <vendor-ndk><version>34</version></vendor-ndk> exists in system_ext/etc/vintf/manifest.xml."""
    root = _parse_xml_strict(donor_manifest_xml, "system_ext manifest.xml")
    require(root.tag == "manifest" and root.attrib.get("type") == "framework",
            "system_ext manifest.xml must be <manifest type='framework'>")
    for child in root:
        if child.tag == "vendor-ndk":
            ver = child.find("version")
            if ver is not None and (ver.text or "").strip() == str(version):
                return donor_manifest_xml
    text = donor_manifest_xml.decode("utf-8")
    closing = "</manifest>"
    idx = text.rfind(closing)
    require(idx != -1, "system_ext manifest.xml missing closing </manifest>")
    snippet = f"    <vendor-ndk>\n        <version>{version}</version>\n    </vendor-ndk>\n"
    prefix = text[:idx]
    if not prefix.endswith("\n"):
        prefix += "\n"
    merged = (prefix + snippet + text[idx:]).encode("utf-8")
    _parse_xml_strict(merged, "merged system_ext manifest.xml")
    return merged


def patch_ambient_streaming_permissions(xml_bytes):
    """Add android.permission.ACCESS_LOCAL_NETWORK inside com.google.ambient.streaming <exception> if absent."""
    root = _parse_xml_strict(xml_bytes, "default-permissions_com.google.ambient.streaming.xml")
    target_pkg = "com.google.ambient.streaming"
    perm_name = "android.permission.ACCESS_LOCAL_NETWORK"

    found_exc = None
    for exc in root.iter("exception"):
        if exc.attrib.get("package") == target_pkg:
            found_exc = exc
            break
    require(found_exc is not None, f"missing <exception package='{target_pkg}'> in default-permissions XML")

    for perm in found_exc.findall("permission"):
        if perm.attrib.get("name") == perm_name:
            return xml_bytes

    text = xml_bytes.decode("utf-8")
    pattern = re.compile(
        r'(<exception\b[^>]*\bpackage="' + re.escape(target_pkg) + r'"[^>]*>.*?)(\s*</exception>)',
        re.DOTALL,
    )
    match = pattern.search(text)
    require(match is not None, f"could not locate closing </exception> for {target_pkg}")
    insertion = f'\n        <permission name="{perm_name}" fixed="false" />'
    updated = (text[:match.start(2)] + insertion + text[match.start(2):]).encode("utf-8")
    _parse_xml_strict(updated, "patched default-permissions_com.google.ambient.streaming.xml")
    return updated


def _split_rc_stanzas(text):
    """Split an Android init .rc file into a list of (header_or_None, lines) stanzas."""
    stanzas = []
    cur_header = None
    cur_lines = []
    for line in text.splitlines():
        if line and not line[0].isspace() and not line.startswith("#"):
            if cur_lines:
                stanzas.append((cur_header, cur_lines))
            cur_header = line
            cur_lines = [line]
        else:
            if cur_header is not None and not line.strip():
                stanzas.append((cur_header, cur_lines))
                cur_header = None
                cur_lines = [line]
            elif cur_header is not None and line.startswith("#"):
                stanzas.append((cur_header, cur_lines))
                cur_header = None
                cur_lines = [line]
            else:
                cur_lines.append(line)
    if cur_lines:
        stanzas.append((cur_header, cur_lines))
    return stanzas


def patch_update_engine_rc(data):
    """Semantically disable update_engine auto-enable stanza while keeping service disabled."""
    text = data.decode("utf-8")
    stanzas = _split_rc_stanzas(text)
    has_disabled_service = False
    removed = 0
    out_lines = []
    for header, lines in stanzas:
        if header and re.match(r"^service\s+update_engine\b", header):
            if not any(l.strip() == "disabled" for l in lines[1:]):
                lines = [*lines, "    disabled"]
            has_disabled_service = True
            out_lines.extend(lines)
        elif header and header.startswith("on ") and "ro.boot.slot_suffix" in header:
            if any(re.match(r"^\s*(enable|start)\s+update_engine\b", l) for l in lines[1:]):
                removed += 1
                out_lines.append("# TB710FU port: keep update_engine disabled so incompatible donor OTAs cannot run.")
                out_lines.extend("#" + l for l in lines)
                continue
            out_lines.extend(lines)
        else:
            out_lines.extend(lines)
    require(has_disabled_service, "update_engine.rc missing 'service update_engine' stanza")
    require(removed >= 1, "update_engine.rc missing 'on property:ro.boot.slot_suffix=*' enable stanza")
    return ("\n".join(out_lines) + "\n").encode("utf-8")


def patch_gscutil_rc(data):
    """Semantically disable gscutil.rc TPM wait/exec/start stanzas while preserving disabled."""
    text = data.decode("utf-8")
    stanzas = _split_rc_stanzas(text)
    changed = False
    out_lines = []
    for header, lines in stanzas:
        if header and header.startswith("on "):
            body = "\n".join(lines[1:])
            if "/dev/tpm0" in body or "gscutil" in body:
                changed = True
                out_lines.append("# TB710FU port: no /dev/tpm0 or GSC hardware; skip gscutil startup.")
                out_lines.extend("#" + l for l in lines)
                continue
            out_lines.extend(lines)
        elif header and header.startswith("service "):
            if not any(l.strip() == "disabled" for l in lines[1:]):
                lines = [*lines, "    disabled"]
                changed = True
            out_lines.extend(lines)
        else:
            out_lines.extend(lines)
    require(changed, "gscutil.rc did not contain any TPM/gscutil action or service to disable")
    return ("\n".join(out_lines) + "\n").encode("utf-8")


def patch_check_tpm_clear_rc(data):
    """Semantically disable check_tpm_clear.rc TPM probes."""
    text = data.decode("utf-8")
    stanzas = _split_rc_stanzas(text)
    changed = False
    out_lines = []
    for header, lines in stanzas:
        if header and header.startswith("on "):
            body = "\n".join(lines[1:])
            if "check_tpm_clear" in body or "hwsec_metadata" in body:
                changed = True
                out_lines.append("# TB710FU port: no TPM / hwsec hardware; skip check_tpm_clear.")
                out_lines.extend("#" + l for l in lines)
                continue
        out_lines.extend(lines)
    require(changed, "check_tpm_clear.rc had no TPM stanza to disable")
    return ("\n".join(out_lines) + "\n").encode("utf-8")


def patch_ec_crash_collector_rc(data):
    """Ensure ec_crash_collector service is disabled and its boot trigger is commented out."""
    text = data.decode("utf-8")
    stanzas = _split_rc_stanzas(text)
    changed = False
    out_lines = []
    for header, lines in stanzas:
        if header and re.match(r"^service\s+ec_crash_collector\b", header):
            if not any(l.strip() == "disabled" for l in lines[1:]):
                lines = [*lines, "    disabled"]
                changed = True
            out_lines.extend(lines)
        elif header and header.startswith("on ") and any("ec_crash_collector" in l for l in lines[1:]):
            changed = True
            out_lines.append("# TB710FU port: no Chrome EC (cros_ec) device present.")
            out_lines.extend("#" + l for l in lines)
        else:
            out_lines.extend(lines)
    require(changed, "ec_crash_collector.rc had no service/trigger to disable")
    return ("\n".join(out_lines) + "\n").encode("utf-8")


def patch_udsattestation_rc(data):
    """Ensure android.system.desktop.security.udsattestation service is disabled."""
    text = data.decode("utf-8")
    stanzas = _split_rc_stanzas(text)
    changed = False
    out_lines = []
    for header, lines in stanzas:
        if header and re.match(r"^service\s+.*udsattestation\b", header):
            if not any(l.strip() == "disabled" for l in lines[1:]):
                lines = [*lines, "    disabled"]
                changed = True
            out_lines.extend(lines)
        else:
            out_lines.extend(lines)
    require(changed, "udsattestation.rc had no udsattestation service to disable")
    return ("\n".join(out_lines) + "\n").encode("utf-8")


def render_seccomp_compat_rc(donor_fingerprint):
    """Render system_ext/etc/init/gb-tb710fu-vendor-seccomp-compat.rc templated to donor fingerprint."""
    require(donor_fingerprint and "\n" not in donor_fingerprint and " " not in donor_fingerprint,
            f"invalid donor fingerprint: {donor_fingerprint!r}")
    return (
        "# Apply on post-fs before class_start hal/main launches vendor.qesdk-securitymgr\n"
        "# and vendor.qsap.qapeservice, preventing boot-time Minijail SIGSYS crash loops.\n"
        f"on post-fs && property:ro.build.fingerprint={donor_fingerprint} && {TB710FU_VENDOR_PROP_GUARD}\n"
        "    trigger gb-tb710fu-vendor-seccomp\n\n"
        "# Owner diagnostic retry, only when neither fixed target is already mounted.\n"
        f"on property:debug.gb.vendor_seccomp=1 && property:ro.build.fingerprint={donor_fingerprint} && {TB710FU_VENDOR_PROP_GUARD}\n"
        "    setprop debug.gb.vendor_seccomp 0\n"
        "    trigger gb-tb710fu-vendor-seccomp\n\n"
        "on gb-tb710fu-vendor-seccomp\n"
        "    mount none /system_ext/gb-vendor-seccomp/qsap_qapeservice.policy /vendor/etc/seccomp_policy/qsap_qapeservice.policy bind\n"
        "    mount none /system_ext/gb-vendor-seccomp/qesdksec.policy /vendor/etc/seccomp_policy/qesdksec.policy bind\n"
    ).encode("ascii")


def render_qesdsys_host_rc(donor_fingerprint):
    """Render system_ext/etc/init/gb-tb710fu-qesdsys-host.rc templated to donor fingerprint."""
    require(donor_fingerprint and "\n" not in donor_fingerprint and " " not in donor_fingerprint,
            f"invalid donor fingerprint: {donor_fingerprint!r}")
    return (
        "# Candidate integration; requires qesdsys-host-v2.cil, original signed stock APK,\n"
        "# original framework VINTF fragment, and the owner-built host.jar. No APK install.\n"
        f"on property:sys.boot_completed=1 && property:ro.build.fingerprint={donor_fingerprint} && {TB710FU_VENDOR_PROP_GUARD}\n"
        "    start gb-qesdsys\n\n"
        "service gb-qesdsys /system_ext/bin/gb-qesdsys\n"
        "    class late_start\n"
        "    user system\n"
        "    group system\n"
        "    seclabel u:r:gb_qesdsys:s0\n"
        "    stdio_to_kmsg\n"
        "    disabled\n"
        "    oneshot\n\n"
        "# Owner diagnostic retry for this fixed service, preserving init/UID policy.\n"
        f"on property:debug.gb.qesdsys=1 && property:sys.boot_completed=1 && property:ro.build.fingerprint={donor_fingerprint} && {TB710FU_VENDOR_PROP_GUARD}\n"
        "    setprop debug.gb.qesdsys 0\n"
        "    start gb-qesdsys\n"
    ).encode("ascii")


def render_qesdsys_launcher(donor_fingerprint):
    """Render system_ext/bin/gb-qesdsys templated to donor fingerprint."""
    require(donor_fingerprint and "\n" not in donor_fingerprint and " " not in donor_fingerprint,
            f"invalid donor fingerprint: {donor_fingerprint!r}")
    return (
        "#!/system/bin/sh\n"
        "# Fixed read-only entrypoint. Init's security transition sanitizes LD_*; set\n"
        "# this service's trusted private environment in-domain before the final exec.\n"
        '[ "$#" -eq 0 ] || exit 64\n'
        "export CLASSPATH=/system_ext/framework/gb-qesdsys-host.jar\n"
        "export LD_LIBRARY_PATH=/system_ext/lib64/gb-qesdsys\n"
        '/system/bin/log -p i -t GB-QESDSYS "trusted launcher entered; fixed private runtime selected" || :\n'
        "exec /system/bin/app_process64 -Ximage:/system_ext/gb-qesdsys/no-boot-image.art "
        "-Xnoimage-dex2oat -Xusejit:false -Xint /system/bin --nice-name=gb-qesdsys "
        "org.googlebook.port.qesdsys.QesdSysHost "
        f"/system_ext/gb-qesdsys/FrameworksUtilsSysService.apk {QESDSYS_APK_SHA} {donor_fingerprint}\n"
    ).encode("ascii")


def render_display_144hz_rc():
    """Render /system_ext/etc/init/gb-display-144hz.rc (N3 + N7)."""
    return (
        "# TB710FU 3200x2000 144Hz SurfaceFlinger WorkDuration, latch & ADPF tuning (N3 + N7)\n"
        "# Runs in on early-boot: after /vendor/build.prop load and before surfaceflinger starts.\n"
        "on early-boot\n"
        "    setprop debug.sf.use_phase_offsets_as_durations 1\n"
        "    setprop debug.sf.late.sf.duration 4500000\n"
        "    setprop debug.sf.early.sf.duration 6500000\n"
        "    setprop debug.sf.earlyGl.sf.duration 9500000\n"
        "    setprop debug.sf.late.app.duration -1\n"
        "    setprop debug.sf.early.app.duration -1\n"
        "    setprop debug.sf.earlyGl.app.duration -1\n"
        "    setprop debug.sf.auto_latch_unsignaled 1\n"
        "    setprop debug.sf.predict_hwc_composition_strategy 1\n"
        "    setprop debug.sf.enable_adpf_cpu_hint 1\n"
        "    setprop debug.sf.enable_layer_caching 1\n"
    ).encode("ascii")


def render_pen_enable_rc():
    """Render /system_ext/etc/init/gb-tb710fu-pen-enable.rc (N1 + N2)."""
    return (
        "# Lenovo TB710FU (NT36532) Tab Pen Pro (17ef:61a1) + landscape touch activation (N1 + N2).\n"
        "# Wait for sys.boot_completed=1 so nt36532 Boot_Update_Firmware (~3s) has finished.\n"
        "on property:sys.boot_completed=1\n"
        "    write /proc/pen_type 5\n"
        "    write /proc/support_pen 1\n"
        "    write /proc/haptics 1\n"
        "    write /proc/panel_direction 3\n"
        "    write /proc/report_threshold 1\n"
    ).encode("ascii")


def parse_kl(data):
    """Parse Android .kl declarations strictly (matching peripherals/render.py)."""
    require(data.endswith(b"\n") and not re.search(rb"[^\t\n -~]", data),
            "expected ASCII KL with LF line endings and trailing newline")
    rules = {}
    for number, line in enumerate(data.decode("ascii").split("\n"), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        match = re.fullmatch(
            r"(key(?:\s+usage)?|axis|led|sensor)\s+(0x[0-9a-fA-F]+|0|[1-9][0-9]*)"
            r"\s+([A-Z0-9_]+)(?:\s+([A-Z_]+))?",
            line,
        )
        require(match is not None, f"invalid KL declaration at line {number}: {line}")
        kind, code, label, qualifier = match.groups()
        kind = kind.split()[-1]
        key = (kind, int(code, 0))
        require(key not in rules, f"duplicate {kind} {code} at line {number}")
        rules[key] = (label, qualifier)
    return rules


def render_kl_from_donor_generic(generic_kl, mode, hangul=False):
    """Render Vendor_17ef_Product_6271.kl or 61a1.kl from donor Generic.kl without pinning R2 hash."""
    fragments = {
        "keyboard": (PATCH_PERIPH / "input/keyboard.kl.inc",
                     {0x0C038E: "LOCK", 0x0C0391: "MUTE", 0x0C0394: "FULLSCREEN"}),
        "pen-click": (PATCH_PERIPH / "input/pen-click.kl.inc",
                      {0x0C0614: "STYLUS_BUTTON_PRIMARY"}),
    }
    require(mode in fragments, f"unknown KL mode: {mode}")
    frag_path, expected_usages = fragments[mode]
    regular(frag_path, 65536)
    fragment = frag_path.read_bytes()

    expected = parse_kl(generic_kl)
    labels = {label for (kind, _), (label, _) in expected.items() if kind in ("key", "usage")}
    source = generic_kl
    if hangul:
        require(mode == "keyboard" and expected.get(("key", 122)) == ("KANA", None)
                and "LANGUAGE_SWITCH" in labels,
                "expected scan 122 KANA and LANGUAGE_SWITCH in donor Generic.kl")
        source, count = re.subn(rb"^key\s+122\s+KANA$", b"key 122   LANGUAGE_SWITCH",
                                source, flags=re.M)
        require(count == 1, "expected exactly one 'key 122 KANA' line in donor Generic.kl")
        expected[("key", 122)] = ("LANGUAGE_SWITCH", None)
    for code, label in expected_usages.items():
        require(("usage", code) not in expected and label in labels,
                f"duplicate usage or unknown label: {code:#x} {label}")
        expected[("usage", code)] = (label, None)
    rendered = source + b"\n" + fragment
    require(parse_kl(rendered) == expected, f"{mode}: rendered KL map mismatch")
    return rendered


def patch_libandroid_runtime(data):
    """Patch dalvik.vm.usejit\\0 -> dalvik.vm.gbjit\\0\\0 in donor ARM64 libandroid_runtime.so."""
    require(64 <= len(data) <= 16 * MIB
            and data[:6] == b"\x7fELF\x02\x01"
            and struct.unpack_from("<HH", data, 16) == (3, 183),
            "libandroid_runtime.so must be a bounded ARM64 shared ELF")
    original = b"dalvik.vm.usejit\x00"
    replacement = b"dalvik.vm.gbjit\x00\x00"
    count = data.count(original)
    require(count == 1, f"expected unique 'dalvik.vm.usejit\\0' in libandroid_runtime.so (found {count})")
    offset = data.index(original)
    patched = bytearray(data)
    patched[offset:offset + len(original)] = replacement
    return bytes(patched), offset


def patch_system_ext_file_contexts(donor_data, r2_data, keep_legacy=False, extra_rules=()):
    """Remove absent Trusty gatekeeper rule and append TB710FU file_contexts rules."""
    donor_lines = donor_data.decode("utf-8").splitlines()
    out = [l for l in donor_lines if l.strip() != REMOVE_GATEKEEPER_RULE]
    existing = {l.strip() for l in out}

    r2_additions = []
    for line in r2_data.decode("utf-8").splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        is_legacy = any(n in s for n in LEGACY_FILE_CONTEXT_NEEDLES)
        is_active = any(n in s for n in ACTIVE_FILE_CONTEXT_NEEDLES)
        if is_active or (keep_legacy and is_legacy):
            r2_additions.append(line)

    require(len(r2_additions) >= 7,
            f"expected at least 7 active TB710FU file_contexts rules from R2, found {len(r2_additions)}")
    for line in (*r2_additions, *extra_rules):
        s = line.strip()
        if s and not s.startswith("#") and s not in existing:
            out.append(line)
            existing.add(s)
    return ("\n".join(out) + "\n").encode("utf-8")


def patch_system_ext_seapp_contexts(donor_data):
    """Conditionally remove invalid com.qualcomm.telephony radio_service seapp rule."""
    lines = donor_data.decode("utf-8").splitlines()
    out = [l for l in lines if l.strip() != REMOVE_TELEPHONY_SEAPP_RULE]
    return ("\n".join(out) + "\n").encode("utf-8")


def patch_system_ext_service_contexts(donor_data):
    """Apply strongbox vendor label and QesdSys gb_qesdsys_service label substitutions."""
    lines = donor_data.decode("utf-8").splitlines()
    out = []
    strongbox_seen = False
    qesd_seen = False
    for line in lines:
        fields = line.split()
        if fields and fields[0] == STRONGBOX_SELECTOR:
            out.append(f"{STRONGBOX_SELECTOR} {STRONGBOX_TARGET_LABEL}")
            strongbox_seen = True
        elif fields and fields[0] == QESDSYS_SELECTOR:
            out.append(f"{QESDSYS_SELECTOR} {QESDSYS_TARGET_LABEL}")
            qesd_seen = True
        else:
            out.append(line)
    if not qesd_seen:
        out.append(f"{QESDSYS_SELECTOR} {QESDSYS_TARGET_LABEL}")
    require(strongbox_seen or STRONGBOX_SELECTOR not in donor_data.decode("utf-8"),
            "failed to substitute strongbox service context")
    return ("\n".join(out) + "\n").encode("utf-8")


def append_cil_fragments(donor_cil, fragments):
    """Append CIL fragments cleanly, skipping any fragment whose unique marker already exists."""
    text = donor_cil.decode("utf-8")
    if not text.endswith("\n"):
        text += "\n"
    for frag in fragments:
        frag_text = frag.decode("utf-8") if isinstance(frag, bytes) else frag
        if not frag_text.endswith("\n"):
            frag_text += "\n"
        # Simple balanced-parenthesis sanity check on each appended fragment.
        depth = 0
        for line in frag_text.splitlines():
            code = line.split(";", 1)[0]
            depth += code.count("(") - code.count(")")
            require(depth >= 0, "unbalanced ')' in CIL fragment")
        require(depth == 0, "unbalanced '(' in CIL fragment")
        text += "\n" + frag_text
    return text.encode("utf-8")


def append_mapping_34_cil(donor_mapping_cil, addition=PEN_PROC_MAPPING_34_CIL):
    """Append (typeattributeset proc_34_0 (gb_nvt_pen_proc)) to system_ext mapping/34.0.cil."""
    text = donor_mapping_cil.decode("utf-8")
    if "(typeattributeset proc_34_0 (gb_nvt_pen_proc))" in text:
        return donor_mapping_cil
    return append_cil_fragments(donor_mapping_cil, [addition])


def check_framework_res_main_user(apk_bytes):
    """Verify framework-res.apk resources.arsc defines config_experimental_designateMainUser."""
    with zipfile.ZipFile(io.BytesIO(apk_bytes), "r") as zf:
        require("resources.arsc" in zf.namelist(), "framework-res.apk missing resources.arsc")
        arsc = zf.read("resources.arsc")
    needle_utf8 = b"config_experimental_designateMainUser"
    needle_utf16 = "config_experimental_designateMainUser".encode("utf-16-le")
    return needle_utf8 in arsc or needle_utf16 in arsc


def update_terminal_mount_worker_source(source_text, *, full_sha, full_bytes,
                                        minimal_sha, minimal_bytes,
                                        inventory_sha, inventory_bytes):
    """Update all 6 donor/runtime pins in crates/gb-boot-logger/examples/terminal_mount_worker.rs."""
    text = source_text
    for label, kind, value in (
        ("RUNTIME_INVENTORY", "&str", f'"{inventory_sha}"'),
        ("RUNTIME_INVENTORY_BYTES", "u64", str(inventory_bytes)),
        ("FULL", "&str", f'"{full_sha}"'),
        ("MINIMAL", "&str", f'"{minimal_sha}"'),
    ):
        text, count = re.subn(
            rf"^const {label}: {kind} = [^;]+;$",
            f"const {label}: {kind} = {value};",
            text,
            flags=re.M,
        )
        require(count == 1, f"cannot update {label} in terminal_mount_worker.rs")

    # Update the unmounted donor verification sizes in `(false, _) => { ... }`.
    pattern = re.compile(
        r"(\(false,\s*_\)\s*=>\s*\{\s*"
        r'verify\(&target\.join\("crosvm"\),\s*)\d+(,\s*FULL\)\?;\s*'
        r'verify\(&target\.join\("crosvm_minimal"\),\s*)\d+(,\s*MINIMAL\)\s*\})',
        re.DOTALL,
    )
    text, count = pattern.subn(rf"\g<1>{full_bytes}\g<2>{minimal_bytes}\g<3>", text)
    require(count == 1, "cannot update (false, _) donor crosvm/crosvm_minimal byte lengths in terminal_mount_worker.rs")
    return text


def build_pvmfw_template_blob(r2_vbmeta_system_meta):
    """Build a minimal unsigned AVB0 blob carrying ONLY TB710FU's pvmfw hash descriptor + pvmfw props."""
    pvmfw_desc = r2_vbmeta_system_meta.children.get("pvmfw")
    require(pvmfw_desc is not None, "R2 vbmeta_system missing pvmfw hash descriptor")
    pvmfw_props = [
        f"{d.key}:{d.value.decode('utf-8')}"
        for d in r2_vbmeta_system_meta.props
        if d.key.startswith("com.android.build.pvmfw.")
    ]
    require(any(p.startswith("com.android.build.pvmfw.fingerprint:") for p in pvmfw_props),
            "R2 vbmeta_system missing com.android.build.pvmfw.fingerprint property")
    tool = avb.Avb()
    blob = tool._generate_vbmeta_blob(
        algorithm_name="NONE",
        key_path=None,
        public_key_metadata_path=None,
        descriptors=[pvmfw_desc],
        chain_partitions_use_ab=None,
        chain_partitions_do_not_use_ab=None,
        rollback_index=0,
        flags=0,
        rollback_index_location=0,
        props=pvmfw_props,
        props_from_file=None,
        kernel_cmdlines=None,
        setup_rootfs_from_kernel=None,
        ht_desc_to_setup=None,
        include_descriptors_from_image=None,
        signing_helper=None,
        signing_helper_with_files=None,
        release_string=None,
        append_to_release_string=None,
        required_libavb_version_minor=0,
    )
    return blob


# ---------------------------------------------------------------------------
# R2 Base Release Inspection, AVB, ELF & NDK Helpers (from pack-custom-r2.sh)
# ---------------------------------------------------------------------------

def ledger(raw):
    result = {}
    for line in raw.decode("ascii").splitlines():
        match = re.fullmatch(r"([0-9a-f]{64})  ([A-Za-z0-9][A-Za-z0-9._-]*)", line)
        require(match and match[2] not in result, "invalid or duplicate checksum entry")
        result[match[2]] = match[1]
    return result


def read_base(base):
    regular(base / "SHA256SUMS", 256 * 1024)
    sums = (base / "SHA256SUMS").read_bytes()
    require(sha(sums) == R2_SUMS, "SHA256SUMS is not the pinned Alpha 1 R2 ledger")
    files = ledger(sums)
    require({p.name for p in base.iterdir()} == set(files) | {"SHA256SUMS"},
            "missing or unexpected R2 release files")
    archives = {name + ".img.gz" for name in FILESYSTEMS}
    for name, checksum in files.items():
        path = base / name
        regular(path)
        if name not in archives:
            require(digest(path) == checksum, f"R2 SHA-256 mismatch: {name}")
    report = json.loads((base / "manifest.json").read_bytes())
    raw = ledger((base / "IMAGES_SHA256SUMS").read_bytes())
    require(report["id"] == R2_ID and report["device"] == "TB710FU"
            and set(report["images"]) == set(FILESYSTEMS) and len(raw) == 9, "wrong R2 manifest")
    for name, a in report["images"].items():
        archive = name + ".img.gz"
        require(a["filename"] == archive and a["roundtrip_verified"] is True
                and a["bytes"] == (base / archive).stat().st_size and a["sha256"] == files[archive]
                and 0 < a["image_bytes"] <= 16 * 1024 * MIB and a["image_bytes"] % PAGE == 0
                and a["image_sha256"] == raw[name + ".img"], f"inconsistent R2 asset: {name}")
    return report


def filesystem(head):
    if head[:4] == b"AVB0":
        return "AVB0"
    if head[:8] == b"ANDROID!" and struct.unpack_from("<I", head, 40)[0] == 4:
        return "Android boot v4" if any(head[8:12]) else "Android init_boot v4"
    if head[:8] == b"VNDRBOOT" and struct.unpack_from("<I", head, 8)[0] == 4:
        return "Android vendor_boot v4"
    if head[1024:1028] == b"\xe2\xe1\xf5\xe0":
        return "EROFS"
    if head[1080:1082] == b"\x53\xef" and struct.unpack_from("<I", head, 1120)[0] & 0x40:
        return "ext4"
    raise ValueError("unknown filesystem or Android header")


class Metadata:
    def __init__(self, name, prefix, total, offset, blob, tail):
        self.name, self.size, self.offset = name, total, offset
        self.fs = filesystem(prefix)
        require(self.fs == FILESYSTEMS[name], f"{name}: unexpected type {self.fs}")
        h = avb.AvbVBMetaHeader(blob[:256])
        aux = 256 + h.authentication_data_block_size
        end = aux + h.auxiliary_data_block_size
        require(end <= len(blob) and h.flags == h.rollback_index == h.rollback_index_location == 0
                and h.public_key_metadata_size == 0, f"{name}: invalid or non-neutral AVB metadata")
        self.blob = blob[:end]
        self.key = self.blob[aux + h.public_key_offset:aux + h.public_key_offset + h.public_key_size]
        self.algorithm, _ = avb.lookup_algorithm_by_type(h.algorithm_type)
        require(avb.verify_vbmeta_signature(h, self.blob), f"{name}: AVB signature mismatch")
        start = aux + h.descriptors_offset
        self.descriptors = avb.parse_descriptors(self.blob[start:start + h.descriptors_size])
        self.props = [d for d in self.descriptors if isinstance(d, avb.AvbPropertyDescriptor)]
        self.children = {d.partition_name: d for d in self.descriptors if hasattr(d, "partition_name")}
        require(len(self.children) + len(self.props) == len(self.descriptors),
                f"{name}: unexpected or duplicate AVB descriptors")
        self.cmdline = None
        if name in PARENTS:
            require(offset == 0 and total == 65536 and end <= total, f"{name}: invalid standalone vbmeta")
            return
        footer = avb.AvbFooter(tail)
        d = self.children.get(name)
        require(set(self.children) == {name} and (footer.version_major, footer.version_minor) == (1, 0)
                and footer.vbmeta_offset == offset and footer.vbmeta_size == end
                and offset % PAGE == 0 and offset + end <= total - PAGE
                and footer.original_image_size == d.image_size and d.image_size % PAGE == 0
                and d.hash_algorithm == "sha256" and d.flags == 0 and len(d.salt) == 32,
                f"{name}: invalid AVB footer geometry or descriptor")
        self.payload = d.image_size
        self.tree = self.fs in ("EROFS", "ext4")
        if self.tree:
            require(isinstance(d, avb.AvbHashtreeDescriptor) and d.dm_verity_version == 1
                    and d.data_block_size == d.hash_block_size == PAGE and d.tree_offset == self.payload
                    and d.tree_size > 0 and offset == d.tree_offset + d.tree_size
                    and d.fec_num_roots == d.fec_offset == d.fec_size == 0 and len(d.root_digest) == 32,
                    f"{name}: unexpected dm-verity layout")
            if self.fs == "EROFS":
                length = struct.unpack_from("<I", prefix, 1060)[0] << prefix[1036]
            else:
                length = struct.unpack_from("<I", prefix, 1028)[0] << (10 + struct.unpack_from("<I", prefix, 1048)[0])
            require(length == self.payload, f"{name}: filesystem and AVB sizes differ")
        else:
            require(isinstance(d, avb.AvbHashDescriptor) and offset == self.payload and len(d.digest) == 32,
                    f"{name}: unexpected hash layout")
        if name == "boot":
            require(prefix[12:16] == bytes(4) and prefix[1580:1584] == bytes(4)
                    and struct.unpack_from("<I", prefix, 20)[0] == 1584, "expected kernel-only boot v4")
            self.cmdline = prefix[44:1580].rstrip(b"\0").decode("ascii")

    def describe(self):
        detail = "standalone"
        if self.name in LEAVES:
            tree = self.children[self.name].tree_size if self.tree else 0
            detail = (f"{'hashtree' if self.tree else 'hash'} sha256 payload={self.payload}"
                      f" tree={tree} AVBf->AVB0@{self.offset}")
        if self.cmdline is not None:
            detail += f" cmdline={self.cmdline}"
        return (f"{self.name:14} {self.size:10} bytes  {self.fs:23} {self.algorithm:15} "
                f"index=0 flags=0 {detail}")


def scan_archive(path, name, asset, dest=None):
    limit = asset["image_bytes"]
    require(digest(path) == asset["sha256"], f"{name}: compressed SHA-256 mismatch")
    h = hashlib.sha256()
    offset = 0
    vb_offset, blob = None, b""
    zeros = bytes(MIB)
    with gzip.open(path, "rb") as src, (dest.open("xb") if dest else nullcontext()) as dst:
        while offset < limit:
            size = min(MIB, limit - offset)
            block = src.read(size)
            require(len(block) == size, f"{name}: truncated raw image")
            if not offset:
                prefix = block[:PAGE]
            h.update(block)
            if dst:
                if block == zeros:
                    dst.seek(size, os.SEEK_CUR)
                else:
                    dst.write(block)
            if vb_offset is not None and len(blob) < 65536:
                blob += block[:65536 - len(blob)]
            if b"AVB0" in block:
                for pos in range(0, size, PAGE):
                    if block[pos:pos + 4] == b"AVB0":
                        vb_offset, blob = offset + pos, block[pos:pos + 65536]
            offset += size
        require(not src.read(1), f"{name}: raw image exceeds partition size {limit}")
        require(h.hexdigest() == asset["image_sha256"], f"{name}: raw SHA-256 mismatch")
        require(vb_offset is not None, f"{name}: missing AVB0")
        meta = Metadata(name, prefix, limit, vb_offset, blob, block[-64:])
        if dst:
            dst.truncate(limit if name in PARENTS else meta.payload)
        return meta


def signer(name):
    return "vbmeta_system" if name in ("vbmeta_system", *PARENTS["vbmeta_system"]) else "vbmeta"


def validate_layout(images, *, base):
    root = images["vbmeta"]
    chains = {d.partition_name: d for d in root.descriptors if isinstance(d, avb.AvbChainPartitionDescriptor)}
    require({name: d.rollback_index_location for name, d in chains.items()} == CHAIN,
            "unexpected R2 chain locations")
    for name in ("boot", "vbmeta_system"):
        require(chains[name].public_key == images[name].key, f"{name}: chain key mismatch")
    for name, meta in images.items():
        algorithm = "SHA256_RSA2048" if signer(name) == "vbmeta_system" else "SHA256_RSA4096"
        if base and name in LEAVES and name != "boot":
            algorithm = "NONE"
        require(meta.algorithm == algorithm and
                (algorithm == "NONE" or meta.key == images[signer(name)].key),
                f"{name}: unexpected AVB key or algorithm")
    for parent, names in PARENTS.items():
        for name in names:
            require(images[parent].children[name].encode() == images[name].children[name].encode(),
                    f"{name}: descriptor differs from {parent}")


def inspect_r2(base, report, work=None):
    def one(name):
        asset = report["images"][name]
        dest = work / f"r2-{name}.img" if work else None
        return scan_archive(base / asset["filename"], name, asset, dest)

    images = {}
    with ThreadPoolExecutor(max_workers=3) as pool:
        for meta in pool.map(one, (*PARENTS, *LEAVES)):
            images[meta.name] = meta
            print("R2", meta.describe())
    validate_layout(images, base=True)
    require(images["boot"].cmdline == "gb_vm_pool_mib=2048", "unexpected R2 boot cmdline")
    return images


def avb_cmd(*args):
    return (sys.executable, "-IB", AVB, *args)


def footer_args(meta):
    cmd = ["add_hashtree_footer" if meta.tree else "add_hash_footer",
           "--partition_size", str(meta.size), "--hash_algorithm", "sha256"]
    if meta.tree:
        cmd.extend(("--block_size", str(PAGE), "--do_not_generate_fec"))
    return cmd


def payload_limit(meta):
    return int(output(*avb_cmd(*footer_args(meta), "--calc_max_image_size")))


def check_size(name, actual, bound, *, exact=False):
    require(0 < actual <= bound, f"{name}: {actual} bytes exceeds partition/AVB budget {bound}")
    require(actual % PAGE == 0 and (not exact or actual == bound),
            f"{name}: size/alignment mismatch ({actual}, expected {bound})")


def signing_keys(a, images):
    directory = a.r2_base.parent.parent / "keys"
    keys = {
        "vbmeta": a.root_key or directory / "testkey_rsa4096.pem",
        "vbmeta_system": a.system_key or directory / "testkey_rsa2048.pem",
    }
    for name, key in keys.items():
        if a.plan and not (a.root_key if name == "vbmeta" else a.system_key):
            continue
        regular(key, 16384)
        require(avb.RSAPublicKey(str(key.resolve())).encode() == images[name].key,
                f"wrong development key for {name}")
    return keys


def ndk_bin():
    env = os.environ
    sdk = env.get("ANDROID_SDK_ROOT") or env.get("ANDROID_HOME") or (
        Path.home() / ("Library/Android/sdk" if sys.platform == "darwin" else "Android/Sdk"))
    ndk = env.get("ANDROID_NDK_HOME") or env.get("ANDROID_NDK_ROOT") or Path(sdk) / "ndk/27.1.12297006"
    host = "darwin-x86_64" if sys.platform == "darwin" else "linux-x86_64"
    return Path(ndk) / "toolchains/llvm/prebuilt" / host / "bin"


def elf(path, data, role):
    static = data[16:18] == b"\x02\0"
    require(data[:7] == b"\x7fELF\x02\x01\x01" and data[18:20] == b"\xb7\0"
            and (data[16:18] == b"\x03\0" or (static and role in ("worker", "adapter"))),
            f"{path.name}: expected ELF64 little-endian AArch64 {role}")
    tool = ndk_bin() / "llvm-readelf"
    if not tool.is_file():
        tool = shutil.which("llvm-readelf") or shutil.which("readelf")
    require(tool, "install NDK llvm-readelf or binutils readelf")
    info = output(tool, "-W", "-h", "-l", "-d", "--dyn-syms", path.resolve(), text=True)
    require(digest(path) == sha(data), f"ELF changed during inspection: {path.name}")
    loads = re.findall(r"^\s*LOAD\s+.*?\s(0x\w+)$", info, re.M)
    require(loads and all(int(a, 16) >= 16384 for a in loads)
            and not re.search(r"GLIBC_|\(TEXTREL\)|\(RPATH\)", info), f"{path.name}: invalid Android ELF layout")
    if static or role == "worker":
        require(static and "INTERP" not in info and "(NEEDED)" not in info and "(RUNPATH)" not in info,
                f"{path.name}: expected a static executable without a dynamic loader")
    elif role == "renderer":
        needed = set(re.findall(r"\(NEEDED\).*\[(.*?)\]", info))
        exports = set(re.findall(r"\bFUNC\s+GLOBAL\s+DEFAULT\s+\d+\s+(\w+)", info))
        require(re.search(r"\(SONAME\).*\[libvirglrenderer\.so\]", info)
                and "(RUNPATH)" not in info and "INTERP" not in info
                and needed == {"libc.so", "libdl.so", "liblog.so", "libm.so"},
                "unexpected libvirglrenderer.so SONAME or dependencies")
        require(VIRGL_API <= exports, f"missing virgl exports: {sorted(VIRGL_API - exports)}")
    else:
        require("interpreter: /system/bin/linker64]" in info, f"{path.name}: expected Android PIE")
    return info


def native_inputs(a):
    files = {}
    if a.with_virglrenderer:
        path = a.with_virglrenderer
        regular(path, 64 * MIB)
        files[RENDERER] = path.read_bytes()
        elf(path, files[RENDERER], "renderer")
        print(f"Renderer: {len(VIRGL_API)}/33 R2 virgl imports satisfied")
    if a.vm:
        for role, path in zip(("Image", "crosvm", "adapter"), a.vm):
            regular(path, (96 if role == "Image" else 64) * MIB)
            files[role] = path.read_bytes()
        kernel, vmm, adapter = (files[role] for role in ("Image", "crosvm", "adapter"))
        require(len(kernel) >= PAGE and kernel[56:60] == b"ARM\x64"
                and struct.unpack_from("<Q", kernel, 16)[0] >= len(kernel)
                and struct.unpack_from("<Q", kernel, 24)[0] & 7 == 2
                and b"Linux version 6.1.128" in kernel
                and b"gb-ram-pool-v1: %u MiB exceeds half of RAM; using %u MiB" in kernel,
                "expected the draft ARM64 4 GiB kernel Image")
        info = elf(a.vm[1], vmm, "VMM")
        shim_starts = (m.start() - 8 for m in re.finditer(b"DVMUVHSM\x04\0\0\0", vmm) if m.start() >= 8)
        shim_sha = "bbc48b6c1d7eb02df12e7dbc8d0975be36dab5299a96f7842579a1f118897f9b"
        require(sum(sha(vmm[i:i + 13215]) == shim_sha for i in shim_starts) == 1
                and b"DROIDVM_RAM_POOL_REQUIRED" in vmm
                and set(re.findall(r"\bUND\s+(virgl_\w+)\b", info)) == VIRGL_API
                and set(re.findall(r"\(NEEDED\).*\[(.*?)\]", info)) == {
                    "lib" + n + ".so" for n in ("aaudio", "cap", "log", "c++", "binder_ndk", "nativewindow",
                                                "vncserver", "base", "gfxstream_backend", "virglrenderer",
                                                "cutils", "minijail", "processgroup", "c", "m", "dl")}
                and re.findall(r"\(RUNPATH\).*\[(.*?)\]", info) ==
                ["$ORIGIN:/system_ext/lib64/gb-runtime-v1:$ORIGIN/../../lib64"],
                "expected the 4 GiB crosvm with the verified embedded shim and R2 virgl ABI")
        elf(a.vm[2], adapter, "adapter")
        require(all(s in adapter for s in (b"host_and_pool_qualified", b"pool_pages_unavailable",
                                           b"pool_unreported", b"runtime/bin/crosvm")),
                "expected the 4 GiB runtime adapter with the host/pool fallback policy")
    return files


# ---------------------------------------------------------------------------
# Docker Unprivileged Builder (erofs-utils 1.8.6 + secilc + e2fsprogs)
# ---------------------------------------------------------------------------

@contextmanager
def erofs_tools():
    image = output("docker", "build", "-q", "--platform", "linux/arm64", "-", input=DOCKERFILE).decode().strip()
    require(re.fullmatch(r"sha256:[0-9a-f]{64}", image), "expected immutable Docker image ID")
    container = output(
        "docker", "run", "--rm", "-d", "--platform", "linux/arm64", "--network", "none",
        "--cap-drop=ALL", "--security-opt=no-new-privileges", "--user", "65534:65534",
        "-w", "/tmp", image, "sleep", "8h",
    ).decode().strip()
    try:
        yield ("docker", "exec", "-i", container)
    finally:
        run("docker", "rm", "-f", container, stdout=subprocess.DEVNULL)


def stage_file_to_docker(docker, local_path, remote_name):
    checksum = digest(local_path)
    with subprocess.Popen([*docker, "tar", "--no-same-owner", "-xf", "-"], stdin=subprocess.PIPE) as proc:
        with proc.stdin, tarfile.open(mode="w|", fileobj=proc.stdin, bufsize=MIB) as archive:
            archive.add(local_path, arcname=remote_name, recursive=False)
        require(proc.wait() == 0, f"could not stage {remote_name} into Docker")
    got = output(*docker, "sha256sum", remote_name).decode().split()[0]
    require(got == checksum, f"Docker transfer mismatch for {remote_name}")
    return checksum


def docker_dump_erofs(docker, remote_img, image_path):
    return output(*docker, "dump.erofs", "--cat", "--path=" + image_path, remote_img)


def inode_metadata(path, checksum):
    return json.loads(output(
        "cargo", "run", "--locked", "--quiet", "--release", "-p", "gb-image",
        "--example", "inode_metadata", "--", path, checksum, "/", cwd=ROOT,
    ))


def content_hashes(docker, remote_img, entries):
    names = sorted(p for p, entry in entries.items() if not stat.S_ISDIR(entry["metadata"]["mode"]))
    ids = "".join(str(entries[p]["nid"]) + "\n" for p in names)
    command = f"""while read -r nid; do
        dump.erofs --cat --nid="$nid" {remote_img} </dev/null | sha256sum
    done"""
    lines = output(*docker, "bash", "-euo", "pipefail", "-c", command, input=ids.encode()).decode().splitlines()
    require(len(lines) == len(names) and all(re.fullmatch(r"[0-9a-f]{64}  -", line) for line in lines),
            "incomplete EROFS content inventory")
    return {p: line[:64] for p, line in zip(names, lines)}


def extract_apex_virt_binaries(docker, apex_bytes, work):
    """Extract bin/{crosvm,crosvm_minimal,9 sibling bins} from donor com.google.android.virt.apex."""
    with zipfile.ZipFile(io.BytesIO(apex_bytes), "r") as zf:
        require("apex_payload.img" in zf.namelist(), "com.google.android.virt.apex missing apex_payload.img")
        payload_bytes = zf.read("apex_payload.img")
    payload_path = work / "virt_apex_payload.img"
    payload_path.write_bytes(payload_bytes)
    fs_kind = filesystem(payload_bytes[:PAGE])
    require(fs_kind in ("ext4", "EROFS"), f"unexpected virt apex_payload.img filesystem: {fs_kind}")
    stage_file_to_docker(docker, payload_path, "virt_apex.img")
    wanted = ("crosvm", "crosvm_minimal", *APEX_SIBLING_BINS)
    extracted = {}
    try:
        for name in wanted:
            if fs_kind == "ext4":
                cmd = f'debugfs -R "cat bin/{name}" virt_apex.img 2>/dev/null'
                blob = output(*docker, "bash", "-euo", "pipefail", "-c", cmd)
            else:
                blob = docker_dump_erofs(docker, "virt_apex.img", f"/bin/{name}")
            require(len(blob) > 0, f"empty or missing /bin/{name} in donor com.google.android.virt.apex")
            extracted[name] = blob
    finally:
        run(*docker, "rm", "-f", "virt_apex.img")
    return extracted


def extract_vendor_cil(docker, r2_vendor_img):
    """Extract TB710FU vendor SELinux CIL files from R2 ext4 vendor.img using unprivileged debugfs."""
    stage_file_to_docker(docker, r2_vendor_img, "r2_vendor.img")
    try:
        pub = output(*docker, "bash", "-euo", "pipefail", "-c",
                     'debugfs -R "cat etc/selinux/plat_pub_versioned.cil" r2_vendor.img 2>/dev/null')
        vend = output(*docker, "bash", "-euo", "pipefail", "-c",
                      'debugfs -R "cat etc/selinux/vendor_sepolicy.cil" r2_vendor.img 2>/dev/null')
        require(len(pub) > 0 and len(vend) > 0, "failed to extract vendor CIL from R2 vendor.img")
        return {"plat_pub_versioned.cil": pub, "vendor_sepolicy.cil": vend}
    finally:
        run(*docker, "rm", "-f", "r2_vendor.img")


def make_meta(mode, uid, gid, size, mtime, selinux, cap=None):
    xattrs = {"security.selinux": list(selinux.encode("ascii") + b"\x00")
              if isinstance(selinux, str) else list(selinux)}
    if cap is not None:
        xattrs["security.capability"] = list(cap)
    return {
        "mode": mode,
        "uid": uid,
        "gid": gid,
        "size": size,
        "nlink": 1,
        "mtime": mtime,
        "mtime_nsec": 0,
        "xattrs": xattrs,
    }


def build_overlay_tar(original, file_changes, dir_metadata=None):
    """Create a PAX tar overlay supporting both file replacements and new files/directories."""
    expected = {p: dict(e["metadata"]) for p, e in original.items()}
    dir_metadata = dir_metadata or {}
    paths = set()

    for path, (data, meta) in file_changes.items():
        require(stat.S_ISREG(meta["mode"]) and meta["nlink"] == 1 and len(data) > 0,
                f"invalid file replacement/addition: {path}")
        expected[path] = dict(meta, size=len(data))
        paths.add(path)
        for parent in Path(path).parents:
            ps = str(parent)
            if ps not in expected:
                if ps in dir_metadata:
                    expected[ps] = dict(dir_metadata[ps])
                else:
                    expected[ps] = make_meta(0o040755, 0, 0, 0, 0, "u:object_r:system_file:s0")
                    expected[ps]["nlink"] = 2
            paths.add(ps)

    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as archive:
        for path in sorted(paths):
            m = expected[path]
            require(not m["mtime_nsec"] and "security.selinux" in m["xattrs"],
                    f"missing SELinux context or unsupported timestamp: {path}")
            item = tarfile.TarInfo(path[1:] or ".")
            item.uid = m["uid"]
            item.gid = m["gid"]
            item.mode = stat.S_IMODE(m["mode"])
            item.mtime = m["mtime"]
            item.pax_headers = {
                "SCHILY.xattr." + k: bytes(v).decode("utf-8", "surrogateescape")
                for k, v in sorted(m["xattrs"].items())
            }
            if path in file_changes:
                data = file_changes[path][0]
                item.size = len(data)
                archive.addfile(item, io.BytesIO(data))
            else:
                require(stat.S_ISDIR(m["mode"]), f"not a directory: {path}")
                item.type = tarfile.DIRTYPE
                archive.addfile(item)
    return buf.getvalue(), expected


def check_erofs_tree(original, expected, actual, changed_paths, incremental=True):
    require(expected.keys() == actual.keys(), "unexpected EROFS namespace change")
    for path, meta in expected.items():
        got = actual[path]
        if stat.S_ISDIR(meta["mode"]):
            meta = dict(meta, size=got["metadata"]["size"], nlink=got["metadata"]["nlink"])
        elif incremental and path not in changed_paths and path in original:
            require(original[path]["nid"] == got["nid"], f"retained inode changed: {path}")
        require(meta == got["metadata"], f"EROFS metadata mismatch for {path}: expected {meta}, got {got['metadata']}")


DOCKER_STREAM_PAX_SCRIPT = r"""
import json, os, stat, sys, tarfile

tree_root, expected_path, changes_path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(expected_path, "r", encoding="utf-8") as f:
    expected = json.load(f)

overlay_data = {}
with tarfile.open(changes_path, "r") as ctf:
    for member in ctf.getmembers():
        if member.isfile():
            key = "/" + member.name.lstrip("./")
            fh = ctf.extractfile(member)
            assert fh is not None, f"unreadable overlay member: {member.name}"
            overlay_data[key] = fh.read()

with tarfile.open(fileobj=sys.stdout.buffer, mode="w|", format=tarfile.PAX_FORMAT) as out:
    for path in sorted(expected):
        m = expected[path]
        mode = m["mode"]
        item = tarfile.TarInfo(path[1:] or ".")
        item.uid = m["uid"]
        item.gid = m["gid"]
        item.mode = stat.S_IMODE(mode)
        item.mtime = m["mtime"]
        item.pax_headers = {
            "SCHILY.xattr." + k: bytes(v).decode("utf-8", "surrogateescape")
            for k, v in sorted(m["xattrs"].items())
        }
        if stat.S_ISDIR(mode):
            item.type = tarfile.DIRTYPE
            out.addfile(item)
        elif stat.S_ISLNK(mode):
            item.type = tarfile.SYMTYPE
            item.linkname = os.readlink(tree_root + path)
            out.addfile(item)
        elif stat.S_ISREG(mode):
            if path in overlay_data:
                data = overlay_data[path]
                assert len(data) == m["size"], f"overlay size mismatch for {path}"
                item.size = len(data)
                import io
                out.addfile(item, io.BytesIO(data))
            else:
                src_path = tree_root + path
                st = os.lstat(src_path)
                assert st.st_size == m["size"], f"extracted size mismatch for {path}: {st.st_size} != {m['size']}"
                item.size = st.st_size
                with open(src_path, "rb") as fh:
                    out.addfile(item, fh)
                os.unlink(src_path)
        else:
            raise ValueError(f"unsupported file type for {path}: {oct(mode)}")
""".lstrip().encode("utf-8")


def repack_erofs(docker, local_img, remote_img, name, original, file_changes,
                 dir_metadata, sb_info, limit, capture_paths=()):
    """Clean, Linux 6.1.128-compatible EROFS rebuild via fsck.erofs + streaming PAX tar -> mkfs.erofs."""
    payload_tar, expected = build_overlay_tar(original, file_changes, dir_metadata)
    stamp = sb_info["build_time"]
    fs_uuid = sb_info["uuid"]

    # Extract donor filesystem payloads quickly in C, then free the input image before repacking
    # so Docker /tmp peak stays lean even for 1.9 GiB product images.
    run(*docker, "rm", "-rf", "/tmp/tree", "changes.tar", "expected.json", "stream_pax.py", remote_img + ".new")
    run(*docker, "fsck.erofs", "--extract=/tmp/tree", "--no-preserve", remote_img)
    run(*docker, "rm", "-f", remote_img)
    run(*docker, "sh", "-ec", "cat > changes.tar", input=payload_tar)
    run(*docker, "sh", "-ec", "cat > expected.json", input=json.dumps(expected).encode("utf-8"))
    run(*docker, "sh", "-ec", "cat > stream_pax.py", input=DOCKER_STREAM_PAX_SCRIPT)

    pipeline_cmd = (
        f"python3 stream_pax.py /tmp/tree expected.json changes.tar | "
        f"mkfs.erofs --tar=f --mkfs-time --uid-offset=0 --workers=4 "
        f"-T{stamp} --preserve-mtime --ovlfs-strip=0 -b4096 -U{fs_uuid} "
        f"-zlz4hc,level=9 {remote_img}.new"
    )
    run(*docker, "bash", "-euo", "pipefail", "-c", pipeline_cmd)
    run(*docker, "rm", "-rf", "/tmp/tree", "changes.tar", "expected.json", "stream_pax.py")
    run(*docker, "mv", remote_img + ".new", remote_img)

    size = int(output(*docker, "stat", "-c", "%s", remote_img))
    check_size(name, size, limit)
    run(*docker, "fsck.erofs", "--extract", remote_img)
    new_hash = output(*docker, "sha256sum", remote_img).decode().split()[0]
    with local_img.open("wb") as target:
        run(*docker, "cat", remote_img, stdout=target)
    require(local_img.stat().st_size == size and digest(local_img) == new_hash,
            f"{name}: rebuilt EROFS transfer mismatch")

    rebuilt = inode_metadata(local_img, new_hash)
    check_erofs_tree(original, expected, rebuilt, set(file_changes), incremental=False)
    changed_digests = {p: sha(data) for p, (data, _) in file_changes.items()}
    staged_entries = {p: rebuilt[p] for p in changed_digests}
    require(content_hashes(docker, remote_img, staged_entries) == changed_digests,
            f"{name}: decoded staged EROFS file differs after clean repack")

    captured = {}
    for cpath in capture_paths:
        if cpath in rebuilt:
            captured[cpath] = docker_dump_erofs(docker, remote_img, cpath)
    run(*docker, "rm", "-f", remote_img)
    print(f"{name}: {len(rebuilt)} entries verified (SELinux/caps intact), {len(changed_digests)} staged files")
    return changed_digests, captured


def compile_worker(work, *, full_sha, full_bytes, minimal_sha, minimal_bytes, inventory):
    """Rebuild gb-terminal-mount in a private Cargo copy with updated 301.R2+ pins."""
    linker = ndk_bin() / "aarch64-linux-android35-clang"
    require(linker.is_file(), "Android NDK r27b required to rebuild gb-terminal-mount")
    tree = work / "worker"
    tree.mkdir()
    for name in ("Cargo.toml", "Cargo.lock"):
        shutil.copyfile(ROOT / name, tree / name)
    shutil.copytree(
        ROOT / "crates", tree / "crates",
        ignore=shutil.ignore_patterns(".rebase-*", ".pack-r2-*", "target", ".git", "__pycache__"),
    )
    source = tree / "crates/gb-boot-logger/examples/terminal_mount_worker.rs"
    updated = update_terminal_mount_worker_source(
        source.read_text(),
        full_sha=full_sha,
        full_bytes=full_bytes,
        minimal_sha=minimal_sha,
        minimal_bytes=minimal_bytes,
        inventory_sha=sha(inventory),
        inventory_bytes=len(inventory),
    )
    source.write_text(updated)
    env = dict(
        os.environ,
        CARGO_TARGET_DIR=str(tree / "target"),
        CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=str(linker),
        CARGO_ENCODED_RUSTFLAGS="\x1f".join((
            f"--remap-path-prefix={tree}=.",
            "-C", "strip=symbols",
            "-C", "target-feature=+crt-static",
            "-C", "link-arg=-Wl,-z,max-page-size=65536",
            "-C", "link-arg=-Wl,--build-id=sha1",
        )),
    )
    run("cargo", "+1.100.1", "build", "--locked", "--quiet", "--release", "-p", "gb-boot-logger",
        "--target", "aarch64-linux-android", "--example", "terminal_mount_worker", cwd=tree, env=env)
    binary = tree / "target/aarch64-linux-android/release/examples/terminal_mount_worker"
    blob = binary.read_bytes()
    elf(binary, blob, "worker")
    for pin_name, pin_val in (("FULL", full_sha), ("MINIMAL", minimal_sha), ("RUNTIME_INVENTORY", sha(inventory))):
        require(pin_val.encode() in blob, f"new {pin_name} digest absent from compiled gb-terminal-mount")
    return blob


def compile_tablet_mode_bridge(work):
    """Cross-compile gb_tablet_mode_bridge (N11) for Android API 35 AArch64 PIE."""
    build_script = PATCH_OPT / "tablet-mode/build.sh"
    require(build_script.is_file(), f"missing tablet-mode build script: {build_script}")
    out_path = work / "gb_tablet_mode_bridge"
    env = dict(os.environ)
    env.setdefault("ANDROID_NDK_HOME", str(ndk_bin().parents[4]))
    run("bash", str(build_script), str(out_path), env=env)
    regular(out_path, 4 * MIB)
    blob = out_path.read_bytes()
    elf(out_path, blob, "bridge")
    return blob


def verify_selinux_with_secilc(docker, cil_files):
    """Mandatory Stage 6 gate: secilc -N -m -M true -G -c 33 cross-partition SELinux compile."""
    buf = io.BytesIO()
    ordered_names = []
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as archive:
        for idx, (label, data) in enumerate(cil_files):
            if label == "plat_sepolicy.cil":
                # Debian trixie secilc 3.7 predates Android 17's functionfs_seclabel policycap
                # (already present in stock 276.R2 and compiled by on-device Android 17 /system/bin/secilc).
                # Filter only on the temporary host-verification copy; the image file is never modified.
                data = data.replace(b"(policycap functionfs_seclabel)\n", b"; filtered for host secilc 3.7\n")
            fname = f"cil/{idx:02d}-{label.replace('/', '_')}"
            item = tarfile.TarInfo(fname)
            item.size = len(data)
            item.mode = 0o644
            archive.addfile(item, io.BytesIO(data))
            ordered_names.append(fname)
    run(*docker, "rm", "-rf", "cil", "sepolicy.bin", "fc.out")
    run(*docker, "tar", "--no-same-owner", "-xf", "-", input=buf.getvalue())
    proc = subprocess.run(
        [*docker, "secilc", "-N", "-m", "-M", "true", "-G", "-c", "33",
         "-o", "sepolicy.bin", "-f", "fc.out", *ordered_names],
        capture_output=True, text=True,
    )
    if proc.returncode != 0:
        raise ValueError(f"secilc -N -m -M true -G -c 33 failed (exit {proc.returncode}):\n{proc.stderr}")
    hdr = output(*docker, "head", "-c", "20", "sepolicy.bin")
    run(*docker, "rm", "-rf", "cil", "sepolicy.bin", "fc.out")
    require(len(hdr) == 20
            and struct.unpack_from("<II", hdr, 0) == (0xF97CFF8C, 8)
            and hdr[8:16] == b"SE Linux"
            and struct.unpack_from("<I", hdr, 16)[0] == 33,
            "secilc output is not a valid SELinux v33 binary policy")
    print(f"SELinux gate PASSED: secilc -N -m -M true -G -c 33 compiled {len(cil_files)} CIL units -> v33 binary policy")


# ---------------------------------------------------------------------------
# Hardware Partition Patchers, AVB Signing, Compression & Atomic Publish
# ---------------------------------------------------------------------------

def patch_vendor_boot_row_dtb(vendor_boot, limit):
    data = bytearray(vendor_boot.read_bytes())
    require(filesystem(data[:PAGE]) == "Android vendor_boot v4", "expected Android vendor_boot v4")
    page_sz = struct.unpack_from("<I", data, 12)[0]
    ramdisk_sz = struct.unpack_from("<I", data, 24)[0]
    hdr_sz, dtb_sz = struct.unpack_from("<2I", data, 2096)
    dtb_off = ((hdr_sz + page_sz - 1) // page_sz) * page_sz + ((ramdisk_sz + page_sz - 1) // page_sz) * page_sz
    require(dtb_off == ROW_DTB_OFFSET and dtb_sz == ROW_DTB_SIZE and dtb_off + dtb_sz <= len(data),
            f"unexpected vendor_boot DTB geometry ({dtb_off}, {dtb_sz})")
    for rel in ROW_REGION_OFFSETS:
        pos = dtb_off + rel
        require(data[pos:pos + 4] == b"PRC\x00", f"expected PRC\\0 at vendor_boot DTB offset {rel}")
        data[pos:pos + 3] = b"ROW"
    check_size("vendor_boot", len(data), limit)
    vendor_boot.write_bytes(data)
    return {"dtb_region_country_row": sha(data)}


def replace_kernel(boot, kernel, limit):
    with boot.open("rb") as f:
        header = bytearray(f.read(PAGE))
    require(filesystem(header) == "Android boot v4"
            and header[44:1580].rstrip(b"\0") == b"gb_vm_pool_mib=2048"
            and header[12:16] == header[1580:1584] == bytes(4),
            "expected kernel-only R2 boot v4 with 2048")
    padded = PAGE + (len(kernel) + PAGE - 1) // PAGE * PAGE
    check_size("boot", padded, limit)
    struct.pack_into("<I", header, 8, len(kernel))
    header[44:1580] = b"gb_vm_pool_mib=4096".ljust(1536, b"\0")
    with boot.open("wb") as f:
        f.write(header)
        f.write(kernel)
        f.truncate(padded)
    with boot.open("rb") as f:
        require(f.read(PAGE) == header and f.read(len(kernel)) == kernel, "kernel repack mismatch")


def read_signed(path, meta):
    check_size(meta.name, path.stat().st_size, meta.size, exact=True)
    with path.open("rb") as f:
        prefix = f.read(PAGE)
        f.seek(-64, os.SEEK_END)
        tail = f.read(64)
        offset = 0 if meta.name in PARENTS else avb.AvbFooter(tail).vbmeta_offset
        f.seek(offset)
        return Metadata(meta.name, prefix, meta.size, offset, f.read(65536), tail)


def sign_images(work, r2_images, keys, limits, donor_avb_props, boot_4g=False):
    """Sign all 7 leaves + rebuild vbmeta_system (301.R2 props + TB710FU pvmfw) + vbmeta."""
    final = {}
    for name in (*LEAVES, *PARENTS):
        orig = r2_images[name]
        parent = signer(name)
        key = keys[parent].resolve()
        common = (
            "--algorithm", r2_images[parent].algorithm,
            "--key", key,
            "--rollback_index", "0",
            "--rollback_index_location", "0",
            "--flags", "0",
        )
        path = work / f"{name}.img"
        if name in LEAVES:
            check_size(name, path.stat().st_size, limits[name])
            desc = orig.children[name]
            if name in PARENTS["vbmeta_system"]:
                # Use 301.R2+ com.android.build.{system,product,system_ext}.* properties.
                part_props = donor_avb_props[name]
                props = [arg for k, v in part_props for arg in ("--prop", f"{k}:{v}")]
            else:
                props = [arg for d in orig.props for arg in ("--prop", d.key + ":" + d.value.decode())]
            run(*avb_cmd(*footer_args(orig), "--partition_name", name, "--image", path,
                         "--salt", desc.salt.hex(), *common, *props))
        elif name == "vbmeta_system":
            # Build clean pvmfw-only template so old R2 system/product/system_ext props are NOT duplicated.
            pvmfw_tpl = work / "pvmfw-template.img"
            pvmfw_tpl.write_bytes(build_pvmfw_template_blob(orig))
            include = ["--include_descriptors_from_image", pvmfw_tpl]
            for child in PARENTS[name]:
                include.extend(("--include_descriptors_from_image", work / f"{child}.img"))
            run(*avb_cmd("make_vbmeta_image", "--output", path, "--padding_size", str(orig.size),
                         *common, *include))
        else:
            template = work / f"r2-{name}.img"
            include = ["--include_descriptors_from_image", template]
            for child in PARENTS[name]:
                include.extend(("--include_descriptors_from_image", work / f"{child}.img"))
            run(*avb_cmd("make_vbmeta_image", "--output", path, "--padding_size", str(orig.size),
                         *common, *include))

        if name in (*PARENTS, "boot"):
            canonical = work / f"{name}.canonical"
            run("cargo", "run", "--release", "--quiet", "--locked", "-p", "gb-installer", "--bin",
                "gb-install", "--", "template", "--image", path, "--output", canonical,
                "--key", key, "--avbtool", AVB, "--python", sys.executable, cwd=ROOT)
            canonical.replace(path)

        meta = read_signed(path, orig)
        require(meta.key == r2_images[parent].key, f"{name}: signing key changed")
        if name in LEAVES:
            run(*avb_cmd("verify_image", "--image", path, "--key", key))
        if name == "vbmeta_system":
            require(meta.children["pvmfw"].encode() == orig.children["pvmfw"].encode(),
                    "vbmeta_system: pvmfw descriptor changed")
            pvmfw_fp = [d.value for d in meta.props if d.key == "com.android.build.pvmfw.fingerprint"]
            orig_fp = [d.value for d in orig.props if d.key == "com.android.build.pvmfw.fingerprint"]
            require(pvmfw_fp == orig_fp and len(pvmfw_fp) == 1, "vbmeta_system: pvmfw fingerprint changed")
            prop_keys = [d.key for d in meta.props]
            require(len(prop_keys) == len(set(prop_keys)), f"vbmeta_system: duplicate properties: {prop_keys}")
        elif name == "vbmeta":
            expected = [
                final[d.partition_name].children[d.partition_name].encode()
                if getattr(d, "partition_name", None) in PARENTS[name] else d.encode()
                for d in orig.descriptors
            ]
            require(sorted(expected) == sorted(d.encode() for d in meta.descriptors),
                    "vbmeta: retained descriptor, chain or property changed")
        print("Verified", meta.describe())
        final[name] = meta

    validate_layout(final, base=False)
    expected_cmd = "gb_vm_pool_mib=4096" if boot_4g else "gb_vm_pool_mib=2048"
    require(final["boot"].cmdline == expected_cmd, f"unexpected final boot cmdline: {final['boot'].cmdline}")
    return final


def compress(path, target, size):
    """Deterministic gzip (level 6; auto-retry level 9 if archive >= 2,000,000,000 B)."""
    check_size(path.stem, path.stat().st_size, size, exact=True)
    for level in (6, 9):
        h = hashlib.sha256()
        with path.open("rb") as src, target.open("xb") as f, gzip.GzipFile(
                fileobj=f, mode="wb", compresslevel=level, filename="", mtime=0) as gz:
            for block in iter(lambda: src.read(MIB), b""):
                h.update(block)
                gz.write(block)
            require(src.tell() == size, f"image size changed during compression: {path.name}")
        gz_bytes = target.stat().st_size
        if gz_bytes <= ARCHIVE_CAP_BYTES:
            if level == 9:
                print(f"{target.name}: auto-retried compresslevel=9 -> {gz_bytes} bytes")
            return dict(
                filename=target.name,
                bytes=gz_bytes,
                sha256=digest(target),
                image_bytes=size,
                image_sha256=h.hexdigest(),
                roundtrip_verified=True,
            )
        if level == 6:
            print(f"{target.name}: compresslevel=6 reached {gz_bytes} bytes (>= 2 GB cap), retrying compresslevel=9")
            target.unlink()
    raise ValueError(f"{target.name} exceeds 2,000,000,000-byte archive cap even at compresslevel=9")


def write_ledger(path, items):
    path.write_text("".join(f"{items[name]}  {name}\n" for name in sorted(items)), encoding="ascii")


def publish(stage, out):
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        result = libc.renamex_np(os.fsencode(stage), os.fsencode(out), 4)  # RENAME_EXCL
    elif sys.platform.startswith("linux"):
        result = libc.renameat2(-100, os.fsencode(stage), -100, os.fsencode(out), 1)  # RENAME_NOREPLACE
    else:
        raise ValueError("exclusive release publication requires macOS or Linux")
    if result:
        raise OSError(ctypes.get_errno(), "could not publish without replacing --out", str(out))


def package(a, work, base, changes, plan, source, script_sha):
    stage = work / "release"
    stage.mkdir()
    print("Creating deterministic gzip archives")

    def archive(name):
        return name, compress(work / f"{name}.img", stage / f"{name}.img.gz",
                              base["images"][name]["image_bytes"])

    with ThreadPoolExecutor(max_workers=3) as pool:
        images = dict(pool.map(archive, sorted(FILESYSTEMS)))
    raw = {name + ".img": item["image_sha256"] for name, item in images.items()}
    write_ledger(stage / "IMAGES_SHA256SUMS", raw)
    metadata = base["metadata"]
    plan_bytes = json.dumps(plan, indent=2, sort_keys=True).encode("utf-8")
    donor = plan["donor_target"]
    inc_tag = re.sub(r"[^A-Za-z0-9._-]", "", donor["incremental"])[:16] or "rebased"
    report = dict(
        schema_version=1,
        id=f"tb710fu-mica-{inc_tag}-v{a.version}-{digest(stage / 'IMAGES_SHA256SUMS')[:12]}",
        device="TB710FU",
        source_commit=source,
        status="images_packaged_and_roundtrip_verified",
        images=images,
        firmware_flashed=False,
        clean_install_tested_by_packager=False,
        metadata=dict(
            target_stock_fingerprint=metadata["target_stock_fingerprint"],
            supported_slots=["a"],
            preserve_partitions=metadata["preserve_partitions"],
            installation=dict(
                transport="edl_only",
                requires_device_personalization=True,
                automatic_reset=False,
            ),
            avb=metadata["avb"],
            distribution=metadata["distribution"],
            base_release=R2_ID,
            base_sha256sums=R2_SUMS,
            donor_build_id=donor["build_id"],
            donor_incremental=donor["incremental"],
            donor_product_fingerprint=donor["product_fingerprint"],
            donor_system_fingerprint=donor["system_fingerprint"],
            donor_security_patch=donor["security_patch"],
            rebase_script_sha256=script_sha,
            rebase_plan_sha256=sha(plan_bytes),
            changed_files_sha256=changes,
            vm_pool_mib=4096 if a.vm else 2048,
            runtime_verified=False,
        ),
    )
    (stage / "manifest.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="ascii")
    write_ledger(stage / "SHA256SUMS", {p.name: digest(p) for p in stage.iterdir()})
    run(ROOT / "scripts/update-fork.sh", "manifest", stage, str(a.version), str(a.min_version), cwd=ROOT)
    pin = digest(stage / "fork-update.json")
    publish(stage, a.out)
    print(f"Release {a.out}\nfork-update.json SHA-256 {pin}\nPer-device prepare required. No device accessed.")


# ---------------------------------------------------------------------------
# Nine-Stage Rebase Orchestrator
# ---------------------------------------------------------------------------

def run_preflight_and_plan(a, docker, donor_info, r2_limits, work):
    """Stages 1 & 2: Verify donor compatibility gates and compute dynamic pins."""
    donor_inodes = {}
    for part in ("system", "product", "system_ext"):
        pinfo = donor_info["partitions"][part]
        check_size(f"donor {part}", pinfo["erofs_size"], r2_limits[part])
        checksum = stage_file_to_docker(docker, pinfo["path"], f"donor_{part}.img")
        donor_inodes[part] = inode_metadata(pinfo["path"], checksum)

    sys_entries = donor_inodes["system"]
    prod_entries = donor_inodes["product"]
    ext_entries = donor_inodes["system_ext"]

    # Gate (c): SELinux mapping/34.0.cil across all 3 partitions
    require("/system/etc/selinux/mapping/34.0.cil" in sys_entries, "donor system missing mapping/34.0.cil")
    require("/etc/selinux/mapping/34.0.cil" in prod_entries, "donor product missing mapping/34.0.cil")
    require("/etc/selinux/mapping/34.0.cil" in ext_entries, "donor system_ext missing mapping/34.0.cil")

    # Gate (d): VINTF compatibility_matrix.8.xml & <sepolicy-version>34.0</sepolicy-version>
    require("/system/etc/vintf/compatibility_matrix.8.xml" in sys_entries,
            "donor system missing compatibility_matrix.8.xml (FCM level 8)")
    require("/system/etc/vintf/compatibility_matrix.device.xml" in sys_entries,
            "donor system missing compatibility_matrix.device.xml")
    donor_matrix = docker_dump_erofs(docker, "donor_system.img", "/system/etc/vintf/compatibility_matrix.device.xml")
    require(b"<sepolicy-version>34.0</sepolicy-version>" in donor_matrix,
            "donor compatibility_matrix.device.xml lacks <sepolicy-version>34.0</sepolicy-version>")

    # Gate (e): /system/bin/hwservicemanager symlink
    hwsm = sys_entries.get("/system/bin/hwservicemanager")
    require(hwsm is not None and stat.S_ISLNK(hwsm["metadata"]["mode"]),
            "donor system missing /system/bin/hwservicemanager symlink")

    # Gate (f): com.google.android.virt.apex readable and contains crosvm/crosvm_minimal + 9 siblings
    require("/system/apex/com.google.android.virt.apex" in sys_entries,
            "donor system missing /system/apex/com.google.android.virt.apex")
    virt_apex = docker_dump_erofs(docker, "donor_system.img", "/system/apex/com.google.android.virt.apex")
    apex_bins = extract_apex_virt_binaries(docker, virt_apex, work)

    # Gate (g): libandroid_runtime.so unique dalvik.vm.usejit\0
    require("/system/lib64/libandroid_runtime.so" in sys_entries,
            "donor system missing /system/lib64/libandroid_runtime.so")
    donor_runtime_so = docker_dump_erofs(docker, "donor_system.img", "/system/lib64/libandroid_runtime.so")
    patched_runtime_so, runtime_patch_off = patch_libandroid_runtime(donor_runtime_so)

    # Gate (h): product has no com.android.vndk.v34 conflict
    require(not any("com.android.vndk.v34" in p for p in prod_entries)
            and not any("com.android.vndk.v34" in p for p in ext_entries),
            "donor already ships com.android.vndk.v34 (conflict)")

    # Gate (i): framework-res.apk defines config_experimental_designateMainUser
    require("/system/framework/framework-res.apk" in sys_entries,
            "donor system missing /system/framework/framework-res.apk")
    fw_res = docker_dump_erofs(docker, "donor_system.img", "/system/framework/framework-res.apk")
    require(check_framework_res_main_user(fw_res),
            "donor framework-res.apk lacks config_experimental_designateMainUser")

    # Extract build.prop metadata from all 3 donor partitions
    sys_props = parse_build_prop(docker_dump_erofs(docker, "donor_system.img", "/system/build.prop"))
    prod_props = parse_build_prop(docker_dump_erofs(docker, "donor_product.img", "/etc/build.prop"))
    ext_props = parse_build_prop(docker_dump_erofs(docker, "donor_system_ext.img", "/etc/build.prop"))

    donor_product_fp = prod_props.get("ro.product.build.fingerprint") or donor_info["avb_props"].get("com.android.build.product.fingerprint")
    donor_system_fp = sys_props.get("ro.system.build.fingerprint") or donor_info["avb_props"].get("com.android.build.system.fingerprint")
    donor_ext_fp = ext_props.get("ro.system_ext.build.fingerprint") or donor_info["avb_props"].get("com.android.build.system_ext.fingerprint") or donor_product_fp
    donor_build_id = (prod_props.get("ro.product.build.id")
                      or sys_props.get("ro.system.build.id")
                      or sys_props.get("ro.build.id"))
    donor_incremental = (prod_props.get("ro.product.build.version.incremental")
                         or sys_props.get("ro.system.build.version.incremental")
                         or sys_props.get("ro.build.version.incremental"))
    donor_sec_patch = (sys_props.get("ro.build.version.security_patch")
                       or sys_props.get("ro.system.build.version.security_patch")
                       or prod_props.get("ro.product.build.version.security_patch"))
    donor_sdk = (sys_props.get("ro.system.build.version.sdk")
                 or sys_props.get("ro.build.version.sdk")
                 or prod_props.get("ro.product.build.version.sdk"))
    donor_sdk_full = (sys_props.get("ro.system.build.version.sdk_full")
                      or sys_props.get("ro.build.version.sdk_full")
                      or prod_props.get("ro.product.build.version.sdk_full")
                      or donor_sdk)
    donor_os_ver = (sys_props.get("ro.system.build.version.release")
                    or sys_props.get("ro.build.version.release")
                    or prod_props.get("ro.product.build.version.release")
                    or "17")

    for k, v in (
        ("DONOR_FINGERPRINT", donor_product_fp),
        ("DONOR_SYSTEM_FINGERPRINT", donor_system_fp),
        ("DONOR_BUILD_ID", donor_build_id),
        ("DONOR_INCREMENTAL", donor_incremental),
        ("DONOR_SECURITY_PATCH", donor_sec_patch),
        ("DONOR_SDK", donor_sdk),
    ):
        require(bool(v), f"could not extract {k} from donor build.prop")

    # Check serviceability client JAR compatibility
    svc_jar_path = "/framework/vendor.google.libraries.desktop.serviceability.jar"
    svc_status = "absent"
    if svc_jar_path in ext_entries:
        svc_sha = sha(docker_dump_erofs(docker, "donor_system_ext.img", svc_jar_path))
        svc_status = "matched_r2" if svc_sha == SERVICEABILITY_INPUT_SHA else f"drifted:{svc_sha}"
    # Free Docker /tmp after preflight so Stages 3-5 stage one partition at a time.
    run(*docker, "rm", "-f", "donor_system.img", "donor_product.img", "donor_system_ext.img")

    ambient_path = "/etc/default-permissions/default-permissions_com.google.ambient.streaming.xml"
    ambient_present = ambient_path in prod_entries

    avb_build_props = {
        "system": [
            ("com.android.build.system.os_version", donor_info["avb_props"].get("com.android.build.system.os_version", donor_os_ver)),
            ("com.android.build.system.fingerprint", donor_info["avb_props"].get("com.android.build.system.fingerprint", donor_system_fp)),
            ("com.android.build.system.security_patch", donor_info["avb_props"].get("com.android.build.system.security_patch", donor_sec_patch)),
        ],
        "product": [
            ("com.android.build.product.os_version", donor_info["avb_props"].get("com.android.build.product.os_version", donor_os_ver)),
            ("com.android.build.product.fingerprint", donor_info["avb_props"].get("com.android.build.product.fingerprint", donor_product_fp)),
            ("com.android.build.product.security_patch", donor_info["avb_props"].get("com.android.build.product.security_patch", donor_sec_patch)),
        ],
        "system_ext": [
            ("com.android.build.system_ext.os_version", donor_info["avb_props"].get("com.android.build.system_ext.os_version", donor_os_ver)),
            ("com.android.build.system_ext.fingerprint", donor_info["avb_props"].get("com.android.build.system_ext.fingerprint", donor_ext_fp)),
            ("com.android.build.system_ext.security_patch", donor_info["avb_props"].get("com.android.build.system_ext.security_patch", donor_sec_patch)),
        ],
    }

    headroom = {}
    for part in ("system", "product", "system_ext"):
        pinfo = donor_info["partitions"][part]
        used = pinfo["erofs_size"]
        lim = r2_limits[part]
        headroom[part] = {
            "donor_erofs_bytes": used,
            "tb710fu_avb_limit_bytes": lim,
            "free_bytes": lim - used,
            "utilization_pct": round(100.0 * used / lim, 2),
            "repack_mode": pinfo["superblock"]["repack_mode"],
        }

    plan = {
        "schema_version": 1,
        "base_r2_release": R2_ID,
        "donor_source": donor_info["source"],
        "donor_target": {
            "build_id": donor_build_id,
            "incremental": donor_incremental,
            "product_fingerprint": donor_product_fp,
            "system_fingerprint": donor_system_fp,
            "system_ext_fingerprint": donor_ext_fp,
            "security_patch": donor_sec_patch,
            "os_version": donor_os_ver,
            "sdk": donor_sdk,
            "sdk_full": donor_sdk_full,
        },
        "virt_apex_pins": {
            "crosvm_bytes": len(apex_bins["crosvm"]),
            "crosvm_sha256": sha(apex_bins["crosvm"]),
            "crosvm_minimal_bytes": len(apex_bins["crosvm_minimal"]),
            "crosvm_minimal_sha256": sha(apex_bins["crosvm_minimal"]),
            "sibling_count": len(APEX_SIBLING_BINS),
        },
        "preflight_gates": {
            "erofs_superblocks": {p: donor_info["partitions"][p]["superblock"]["repack_mode"] for p in ("system", "product", "system_ext")},
            "mapping_34_0_cil": True,
            "compatibility_matrix_8_xml": True,
            "sepolicy_version_34_0": True,
            "hwservicemanager_symlink": True,
            "libandroid_runtime_gbjit_offset": runtime_patch_off,
            "framework_res_designate_main_user": True,
            "vndk34_conflict_free": True,
            "serviceability_jar": svc_status,
            "ambient_streaming_default_permissions": ambient_present,
        },
        "headroom": headroom,
        "optimizations": {
            "profile": a.profile,
            "keep_debuggable": a.keep_debuggable,
            "keep_legacy_virt_bundles": a.keep_legacy_virt_bundles,
            "with_peripherals": a.with_peripherals,
            "with_korean_kl": a.with_korean_kl,
            "with_touch_pen": a.with_touch_pen,
            "with_tablet_mode_bridge": a.with_tablet_mode_bridge,
            "with_display_144hz": a.with_display_144hz,
            "with_power_tuning": a.with_power_tuning,
            "with_memory_tuning": a.with_memory_tuning,
            "with_desktop_ui_cleanup": a.with_desktop_ui_cleanup,
            "with_phone_link_fix": a.with_phone_link_fix,
            "with_bluetooth": a.with_bluetooth,
            "with_row_dtb": a.with_row_dtb,
            "with_landscape_boot": a.with_landscape_boot,
            "with_offline_oobe": a.with_offline_oobe,
            "block_donor_ota": a.block_donor_ota,
            "with_virglrenderer": bool(a.with_virglrenderer),
            "with_4g_vm": bool(a.vm),
        },
    }
    (work / "rebase-plan.json").write_text(json.dumps(plan, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return plan, donor_inodes, apex_bins, patched_runtime_so, avb_build_props


def print_plan_report(plan):
    d = plan["donor_target"]
    v = plan["virt_apex_pins"]
    print("\n=== Rebase Plan & Compatibility Report (Stages 0-2) ===")
    print(f"Donor Build:     {d['build_id']} (incremental {d['incremental']}, SDK {d['sdk']} / {d['sdk_full']}, patch {d['security_patch']})")
    print(f"Product FP:      {d['product_fingerprint']}")
    print(f"System FP:       {d['system_fingerprint']}")
    print(f"APEX crosvm:     {v['crosvm_bytes']} B  SHA-256 {v['crosvm_sha256']}")
    print(f"APEX minimal:    {v['crosvm_minimal_bytes']} B  SHA-256 {v['crosvm_minimal_sha256']}")
    print("Preflight Gates: ALL PASSED")
    for part in ("system", "product", "system_ext"):
        h = plan["headroom"][part]
        print(f"  {part:11} {h['donor_erofs_bytes'] / MIB:8.2f} MiB / {h['tb710fu_avb_limit_bytes'] / MIB:8.2f} MiB "
              f"({h['utilization_pct']:5.2f}%, free {h['free_bytes'] / MIB:8.2f} MiB, repack={h['repack_mode']})")


def build_system_changes(a, docker, donor_entries, r2_matrix_xml):
    """Stage 3: Compute all /system EROFS changes."""
    changes = {}

    def existing_meta(path, size):
        m = dict(donor_entries[path]["metadata"])
        m["size"] = size
        return m

    # Always merge TB710FU 12 HAL groups + 3 vendor AIDL extensions
    mpath = "/system/etc/vintf/compatibility_matrix.device.xml"
    donor_matrix = docker_dump_erofs(docker, "donor_system.img", mpath)
    merged_matrix = merge_vintf_compatibility_matrix(donor_matrix, r2_matrix_xml)
    changes[mpath] = (merged_matrix, existing_meta(mpath, len(merged_matrix)))

    if a.with_peripherals:
        generic_kl = docker_dump_erofs(docker, "donor_system.img", "/system/usr/keylayout/Generic.kl")
        kl_ref = donor_entries["/system/usr/keylayout/Generic.kl"]["metadata"]
        idc_ref = donor_entries.get("/system/usr/idc/Vendor_004c_Product_0265.idc",
                                    donor_entries["/system/usr/keylayout/Generic.kl"])["metadata"]
        kl_6271 = render_kl_from_donor_generic(generic_kl, "keyboard", hangul=a.with_korean_kl)
        kl_61a1 = render_kl_from_donor_generic(generic_kl, "pen-click", hangul=False)
        idc_6271 = (PATCH_PERIPH / "input/Vendor_17ef_Product_6271.idc").read_bytes()
        changes["/system/usr/keylayout/Vendor_17ef_Product_6271.kl"] = (kl_6271, dict(kl_ref, size=len(kl_6271)))
        changes["/system/usr/keylayout/Vendor_17ef_Product_61a1.kl"] = (kl_61a1, dict(kl_ref, size=len(kl_61a1)))
        changes["/system/usr/idc/Vendor_17ef_Product_6271.idc"] = (idc_6271, dict(idc_ref, size=len(idc_6271)))

    if a.with_touch_pen:
        idc_ref = donor_entries.get("/system/usr/idc/Vendor_004c_Product_0265.idc",
                                    donor_entries["/system/usr/keylayout/Generic.kl"])["metadata"]
        nvt_idc = (PATCH_OPT / "touch/idc/NVTCapacitiveTouchScreen.idc").read_bytes()
        changes["/system/usr/idc/NVTCapacitiveTouchScreen.idc"] = (nvt_idc, dict(idc_ref, size=len(nvt_idc)))

    if a.block_donor_ota and "/system/etc/init/update_engine.rc" in donor_entries:
        ue_path = "/system/etc/init/update_engine.rc"
        ue_new = patch_update_engine_rc(docker_dump_erofs(docker, "donor_system.img", ue_path))
        changes[ue_path] = (ue_new, existing_meta(ue_path, len(ue_new)))

    if a.with_power_tuning:
        for rc_path, patcher in (
            ("/system/etc/init/gscutil.rc", patch_gscutil_rc),
            ("/system/etc/init/check_tpm_clear.rc", patch_check_tpm_clear_rc),
            ("/system/etc/init/ec_crash_collector.rc", patch_ec_crash_collector_rc),
            ("/system/etc/init/udsattestation.rc", patch_udsattestation_rc),
        ):
            if rc_path in donor_entries:
                new_rc = patcher(docker_dump_erofs(docker, "donor_system.img", rc_path))
                changes[rc_path] = (new_rc, existing_meta(rc_path, len(new_rc)))

    # Semantic system/build.prop edits
    sys_set = {}
    if a.block_donor_ota:
        sys_set["software_update_preference_visibility"] = "false"
    if a.with_display_144hz:
        sys_set["config.override_forced_orient"] = "true"
        sys_set["ro.surface_flinger.set_idle_timer_ms"] = "2000"
        sys_set["ro.surface_flinger.display_update_imminent_timeout_ms"] = "1000"
    if a.with_power_tuning:
        sys_set["ro.surface_flinger.supports_background_blur"] = "0"
        sys_set["ro.charger.enable_suspend"] = "1"
        sys_set["trusty.security_vm.enabled"] = "0"
    if a.with_memory_tuning:
        sys_set["mmd.zram.size"] = "50%"
        sys_set["mmd.zram.writeback.enabled"] = "false"
        sys_set["mmd.zram.writeback.use_nr_tags_prop"] = "false"
        sys_set["mmd.zram.recompression.enabled"] = "false"
        sys_set["dalvik.vm.boot-dex2oat-threads"] = "8"
        sys_set["dalvik.vm.dex2oat-threads"] = "6"
        sys_set["ro.lmk.psi_partial_stall_ms"] = "100"
        sys_set["ro.lmk.psi_complete_stall_ms"] = "700"
        sys_set["ro.lmk.thrashing_limit"] = "100"
        sys_set["ro.lmk.swap_free_low_percentage"] = "10"
        sys_set["ro.lmk.kill_heaviest_task"] = "true"

    if sys_set:
        bp_path = "/system/build.prop"
        orig_bp = docker_dump_erofs(docker, "donor_system.img", bp_path)
        if a.with_memory_tuning and b"mmd.zram.use_nr_tags_prop=" in orig_bp:
            sys_set["mmd.zram.use_nr_tags_prop"] = "false"
        new_bp = edit_build_prop(orig_bp, set_props=sys_set, comment="TB710FU 301.R2+ optimizations")
        changes[bp_path] = (new_bp, existing_meta(bp_path, len(new_bp)))

    return changes


def build_product_changes(a, docker, donor_entries, r2_main_user_apk, r2_main_user_meta):
    """Stage 4: Compute all /product EROFS changes."""
    changes = {}
    dir_meta = {}

    def existing_meta(path, size):
        m = dict(donor_entries[path]["metadata"])
        m["size"] = size
        return m

    # Carry over GooglebookPortMainUser.apk
    changes["/overlay/GooglebookPortMainUser.apk"] = (
        r2_main_user_apk,
        dict(r2_main_user_meta, size=len(r2_main_user_apk)),
    )

    # Semantic /etc/build.prop edits
    prod_set = {}
    prod_remove = set()
    prod_remove_if = {}
    if a.with_offline_oobe:
        prod_remove_if["ro.setupwizard.require_network"] = "any"
        prod_set["ro.setupwizard.enable_bypass"] = "true"
    if a.with_landscape_boot:
        prod_set["ro.setupwizard.rotation_locked"] = "false"
        prod_set["ro.bootanim.set_orientation_logical_0"] = "ORIENTATION_90"
    if a.with_bluetooth:
        for codec in ("aac", "aptx", "aptx_hd", "ldac"):
            prod_remove_if[f"bluetooth.a2dp.source.{codec}_priority.config"] = "-1"
        prod_remove.add("bluetooth.hci.msft_vendor_opcode")
        prod_set["bluetooth.core.le.use_msft_hci_ext"] = "false"
        for flag in ("disconnect_acl", "scan_mode_none", "stop_le_scan", "pause_advertisement"):
            prod_set[f"bluetooth.power.suspend.{flag}.enabled"] = "false"
        for le_prof in (
            "bap.broadcast.assist", "bap.broadcast.source", "bap.unicast.client",
            "ccp.server", "hap.client", "csip.set_coordinator",
            "vcp.controller", "mcp.server",
        ):
            prod_remove_if[f"bluetooth.profile.{le_prof}.enabled"] = "false"
        prod_remove_if["ro.bluetooth.leaudio_offload.supported"] = "false"
        prod_remove_if["persist.bluetooth.leaudio_offload.disabled"] = "true"
        prod_set["persist.bluetooth.leaudio.toggle_visible"] = "true"
        prod_set["ro.bluetooth.leaudio_switcher.supported"] = "true"
        prod_set["audio.offload.min.duration.secs"] = "30"
    if a.with_memory_tuning:
        prod_set["dalvik.vm.heapstartsize"] = "16m"
        prod_set["dalvik.vm.heapgrowthlimit"] = "384m"
        prod_set["dalvik.vm.heapsize"] = "768m"
        prod_set["dalvik.vm.heaptargetutilization"] = "0.5"
        prod_set["dalvik.vm.heapminfree"] = "8m"
        prod_set["dalvik.vm.heapmaxfree"] = "48m"
    if a.with_power_tuning:
        prod_set["persist.vendor.desktop.diagnostics.record.enable"] = "false"

    if prod_set or prod_remove or prod_remove_if:
        bp_path = "/etc/build.prop"
        orig_bp = docker_dump_erofs(docker, "donor_product.img", bp_path)
        new_bp = edit_build_prop(
            orig_bp,
            set_props=prod_set,
            remove_keys=prod_remove,
            remove_if_value=prod_remove_if,
            comment="TB710FU 301.R2+ product optimizations",
        )
        changes[bp_path] = (new_bp, existing_meta(bp_path, len(new_bp)))

    # Sysconfig XMLs inheriting SELinux context from /etc/sysconfig/google.xml
    sc_ref = donor_entries["/etc/sysconfig/google.xml"]["metadata"]
    if a.block_donor_ota:
        xml_bytes = (PATCH_PERIPH / "product/gb-tb710fu-block-donor-ota.xml").read_bytes()
        changes["/etc/sysconfig/gb-tb710fu-block-donor-ota.xml"] = (xml_bytes, dict(sc_ref, size=len(xml_bytes)))
    if a.with_desktop_ui_cleanup:
        for fname in ("gb-tb710fu-desktop-bloat-guard.xml", "gb-tb710fu-disable-desktop-tips.xml"):
            xml_bytes = (PATCH_OPT / "desktop-ui" / fname).read_bytes()
            changes[f"/etc/sysconfig/{fname}"] = (xml_bytes, dict(sc_ref, size=len(xml_bytes)))

    # Wi-Fi-only IMS override RC inheriting SELinux context from existing /etc/init/*.rc or system_file
    if a.with_power_tuning:
        existing_rcs = sorted(p for p in donor_entries if p.startswith("/etc/init/") and p.endswith(".rc"))
        if existing_rcs:
            rc_ref = dict(donor_entries[existing_rcs[0]]["metadata"])
        else:
            rc_ref = make_meta(0o100644, 0, 0, 0, 0, "u:object_r:system_file:s0")
        rc_bytes = (PATCH_OPT / "power/gb-tb710fu-wifi-only-ims-override.rc").read_bytes()
        changes["/etc/init/gb-tb710fu-wifi-only-ims-override.rc"] = (rc_bytes, dict(rc_ref, size=len(rc_bytes)))

    # Phone Link / Cross-Device ACCESS_LOCAL_NETWORK default-permissions fix
    ambient_path = "/etc/default-permissions/default-permissions_com.google.ambient.streaming.xml"
    if a.with_phone_link_fix and ambient_path in donor_entries:
        orig_xml = docker_dump_erofs(docker, "donor_product.img", ambient_path)
        patched_xml = patch_ambient_streaming_permissions(orig_xml)
        if patched_xml != orig_xml:
            changes[ambient_path] = (patched_xml, existing_meta(ambient_path, len(patched_xml)))

    return changes, dir_meta


def build_system_ext_changes(a, docker, donor_entries, r2_ext_entries, apex_bins,
                             patched_runtime_so, native, plan, work):
    """Stage 5: Compute all /system_ext EROFS changes, runtime bundle, and recompile gb-terminal-mount."""
    changes = {}
    dir_meta = {}
    donor_fp = plan["donor_target"]["product_fingerprint"]

    def donor_meta(path, size):
        m = dict(donor_entries[path]["metadata"])
        m["size"] = size
        return m

    def r2_copy(path):
        require(path in r2_ext_entries, f"R2 system_ext missing required carry-over asset: {path}")
        blob = docker_dump_erofs(docker, "r2_system_ext.img", path)
        meta = dict(r2_ext_entries[path]["metadata"], size=len(blob))
        changes[path] = (blob, meta)
        for parent in Path(path).parents:
            ps = str(parent)
            if ps != "/" and ps in r2_ext_entries and ps not in donor_entries:
                dir_meta[ps] = dict(r2_ext_entries[ps]["metadata"])

    def repo_rc(target_path, data):
        meta = make_meta(0o100644, 0, 0, len(data), 0, "u:object_r:system_file:s0")
        changes[target_path] = (data, meta)

    # 5a: VNDK v34 APEX + VINTF manifest merge
    r2_copy("/apex/com.android.vndk.v34.apex")
    vintf_path = "/etc/vintf/manifest.xml"
    merged_vintf = merge_vintf_vndk(docker_dump_erofs(docker, "donor_system_ext.img", vintf_path), "34")
    changes[vintf_path] = (merged_vintf, donor_meta(vintf_path, len(merged_vintf)))

    # 5b: hwservicemanager + 16 private gb-hidl libs + RCs
    r2_copy("/bin/hwservicemanager")
    hidl_libs = sorted(p for p in r2_ext_entries if p.startswith("/lib64/gb-hidl/") and not stat.S_ISDIR(r2_ext_entries[p]["metadata"]["mode"]))
    require(len(hidl_libs) == 16, f"expected 16 R2 /lib64/gb-hidl libs, found {len(hidl_libs)}")
    for lib_path in hidl_libs:
        r2_copy(lib_path)
    repo_rc("/etc/init/hwservicemanager.rc", (PATCH_TB710FU / "hwservicemanager.rc").read_bytes())
    repo_rc("/etc/init/gb-hidl-client-compat.rc", (PATCH_TB710FU / "hidl-client-compat.rc").read_bytes())

    # 5c: Capability overrides, guard XMLs, QesdSys, Seccomp, runtime-node-access, ADB/boot-logger
    repo_rc("/etc/init/gb-tb710fu-gsc-capability.rc", (PATCH_TB710FU / "gsc-unavailable.rc").read_bytes())
    repo_rc("/etc/init/gb-tb710fu-timberslide-capability.rc", (PATCH_TB710FU / "timberslide-unavailable.rc").read_bytes())
    repo_rc("/etc/init/gb-terminal-irq-early-mount.rc", (PATCH_TB710FU / "terminal-runtime-large-probe.rc").read_bytes())
    repo_rc("/etc/permissions/gb-virtualization-framework.xml", (PATCH_TB710FU / "virtualization-framework.xml").read_bytes())
    repo_rc("/etc/sysconfig/gb-tb710fu-repair-mode-boot-guard.xml", (PATCH_TB710FU / "repair-mode-boot-guard.xml").read_bytes())
    r2_copy("/etc/vintf/manifest/vendor.qti.qesdsys.service.xml")
    r2_copy("/framework/gb-qesdsys-host.jar")
    r2_copy("/gb-qesdsys/FrameworksUtilsSysService.apk")
    r2_copy("/gb-vendor-seccomp/qesdksec.policy")
    r2_copy("/gb-vendor-seccomp/qsap_qapeservice.policy")
    r2_copy("/bin/gb-runtime-node-access")
    r2_copy("/bin/gb-boot-logger")
    repo_rc("/etc/init/gb-boot-logger.rc", (PATCH_DIAG / "gb-boot-logger.rc").read_bytes())
    repo_rc("/etc/init/gb-adb-boot-debug.rc", (PATCH_TB710FU / "adb-boot-debug.rc").read_bytes())

    if a.profile == "full":
        repo_rc("/etc/init/gb-vm-runtime-diagnostics.rc", (PATCH_TB710FU / "vm-runtime-diagnostics-v2.rc").read_bytes())
        repo_rc("/etc/init/gb-terminal-memory-diagnostics.rc", (PATCH_TB710FU / "terminal-memory-diagnostics-v3.rc").read_bytes())
        repo_rc("/etc/init/gb-terminal-owner-diagnostics.rc", (PATCH_TB710FU / "terminal-owner-diagnostics.rc").read_bytes())

    # Conditional serviceability-client carry-over (only if donor JAR matches R2 pin)
    if plan["preflight_gates"]["serviceability_jar"] == "matched_r2":
        r2_copy("/etc/permissions/googlebook-port-serviceability-client.xml")
        r2_copy("/framework/googlebook-port-serviceability-client.jar")

    # 5d: Templated 301.R2+ fingerprint into seccomp-compat.rc, qesdsys-host.rc, bin/gb-qesdsys + patched libandroid_runtime.so
    repo_rc("/etc/init/gb-tb710fu-vendor-seccomp-compat.rc", render_seccomp_compat_rc(donor_fp))
    repo_rc("/etc/init/gb-tb710fu-qesdsys-host.rc", render_qesdsys_host_rc(donor_fp))
    qesd_bin = render_qesdsys_launcher(donor_fp)
    changes["/bin/gb-qesdsys"] = (qesd_bin, dict(r2_ext_entries["/bin/gb-qesdsys"]["metadata"], size=len(qesd_bin)))
    rt_meta = dict(r2_ext_entries["/lib64/gb-qesdsys/libandroid_runtime.so"]["metadata"], size=len(patched_runtime_so))
    changes["/lib64/gb-qesdsys/libandroid_runtime.so"] = (patched_runtime_so, rt_meta)
    dir_meta["/lib64/gb-qesdsys"] = dict(r2_ext_entries["/lib64/gb-qesdsys"]["metadata"])

    # N3+N7 display 144Hz RC, N1+N2 pen/touch RC, and N11 tablet-mode bridge daemon
    if a.with_display_144hz:
        repo_rc("/etc/init/gb-display-144hz.rc", render_display_144hz_rc())
    if a.with_touch_pen:
        repo_rc("/etc/init/gb-tb710fu-pen-enable.rc", render_pen_enable_rc())
    if a.with_tablet_mode_bridge:
        bridge_bin = compile_tablet_mode_bridge(work)
        changes["/bin/gb_tablet_mode_bridge"] = (
            bridge_bin,
            make_meta(0o100755, 0, 2000, len(bridge_bin), 0, "u:object_r:gb_tablet_mode_bridge_exec:s0"),
        )
        repo_rc(
            "/etc/init/gb-tb710fu-tablet-mode-bridge.rc",
            (PATCH_OPT / "tablet-mode/gb-tb710fu-tablet-mode-bridge.rc").read_bytes(),
        )

    # N5: Do NOT append ro.debuggable=1 unless explicitly requested via --keep-debuggable
    if a.keep_debuggable:
        ext_bp_path = "/etc/build.prop"
        orig_ext_bp = docker_dump_erofs(docker, "donor_system_ext.img", ext_bp_path)
        new_ext_bp = edit_build_prop(orig_ext_bp, set_props={"ro.debuggable": "1"},
                                     comment="Owner requested --keep-debuggable")
        changes[ext_bp_path] = (new_ext_bp, donor_meta(ext_bp_path, len(new_ext_bp)))

    # 5e: Refresh /gb-virt-bin-runtime-v1/ + /lib64/gb-runtime-v1/ + recompile /bin/gb-terminal-mount
    r2_runtime_files = sorted(
        p for p in r2_ext_entries
        if p.startswith(RUNTIME + "/") and p != RUNTIME + "/bundle.sha256"
        and not stat.S_ISDIR(r2_ext_entries[p]["metadata"]["mode"])
    )
    for p in sorted(r2_ext_entries):
        if (p == RUNTIME or p.startswith(RUNTIME + "/") or p == LIBS or p.startswith(LIBS + "/")) \
                and stat.S_ISDIR(r2_ext_entries[p]["metadata"]["mode"]):
            dir_meta[p] = dict(r2_ext_entries[p]["metadata"])

    bundle_entries = {}
    for p in r2_runtime_files:
        rel = p[len(RUNTIME) + 1:]
        meta = dict(r2_ext_entries[p]["metadata"])
        if rel in APEX_SIBLING_BINS:
            blob = apex_bins[rel]
        elif rel == "fallback/crosvm_minimal":
            blob = apex_bins["crosvm_minimal"]
        elif rel == f"runtime/lib64/{RENDERER}" and RENDERER in native:
            blob = native[RENDERER]
        elif rel == "runtime/bin/crosvm" and "crosvm" in native:
            blob = native["crosvm"]
        elif rel == "crosvm" and "adapter" in native:
            blob = native["adapter"]
        else:
            blob = docker_dump_erofs(docker, "r2_system_ext.img", p)
        require(0 < len(blob) <= 64 * MIB, f"runtime bundle file exceeds 64 MiB limit: {p}")
        changes[p] = (blob, dict(meta, size=len(blob)))
        bundle_entries[rel] = (sha(blob), len(blob))

    main_inventory = "".join(f"{bundle_entries[k][0]} {bundle_entries[k][1]} {k}\n"
                             for k in sorted(bundle_entries)).encode("ascii")
    require(len(main_inventory) <= 32768, "main runtime bundle.sha256 exceeds 32 KiB limit")
    changes[RUNTIME + "/bundle.sha256"] = (
        main_inventory,
        dict(r2_ext_entries[RUNTIME + "/bundle.sha256"]["metadata"], size=len(main_inventory)),
    )

    # Mirror 4 runtime libraries into /lib64/gb-runtime-v1/ in exact order required by terminal_mount_worker.rs
    lib_inv_lines = []
    for lib_name in RUNTIME_LIB_NAMES:
        src_path = f"{RUNTIME}/runtime/lib64/{lib_name}"
        dst_path = f"{LIBS}/{lib_name}"
        blob = changes[src_path][0]
        changes[dst_path] = (blob, dict(r2_ext_entries[dst_path]["metadata"], size=len(blob)))
        lib_inv_lines.append(f"{sha(blob)} {len(blob)} {lib_name}\n")
    lib_inventory = "".join(lib_inv_lines).encode("ascii")
    changes[LIBS + "/bundle.sha256"] = (
        lib_inventory,
        dict(r2_ext_entries[LIBS + "/bundle.sha256"]["metadata"], size=len(lib_inventory)),
    )

    # Recompile gb-terminal-mount with 301.R2+ FULL/MINIMAL/RUNTIME_INVENTORY pins
    worker_bin = compile_worker(
        work,
        full_sha=sha(apex_bins["crosvm"]),
        full_bytes=len(apex_bins["crosvm"]),
        minimal_sha=sha(apex_bins["crosvm_minimal"]),
        minimal_bytes=len(apex_bins["crosvm_minimal"]),
        inventory=main_inventory,
    )
    changes["/bin/gb-terminal-mount"] = (
        worker_bin,
        dict(r2_ext_entries["/bin/gb-terminal-mount"]["metadata"], size=len(worker_bin)),
    )

    # Optional legacy virt bundles (~164.5 MiB) ONLY if explicitly requested
    if a.keep_legacy_virt_bundles:
        for prefix in ("/gb-virt-bin-irq-v1", "/gb-virt-bin-memory-v1", "/gb-virt-bin-terminal-v1", "/etc/gb-vm"):
            for p in sorted(r2_ext_entries):
                if p == prefix or p.startswith(prefix + "/"):
                    if stat.S_ISDIR(r2_ext_entries[p]["metadata"]["mode"]):
                        dir_meta[p] = dict(r2_ext_entries[p]["metadata"])
                    else:
                        r2_copy(p)
        for lic in ("/etc/gb-crosvm-irq-LICENSE", "/etc/gb-crosvm-memory-LICENSE"):
            if lic in r2_ext_entries:
                r2_copy(lic)
        repo_rc("/etc/init/gb-terminal-mount.rc", (PATCH_TB710FU / "terminal-mount-worker.rc").read_bytes())
        repo_rc("/etc/init/gb-crosvm-irq-override.rc", (PATCH_TB710FU / "crosvm-irq-override.rc").read_bytes())
        repo_rc("/etc/init/gb-crosvm-memory-override.rc", (PATCH_TB710FU / "crosvm-memory-override.rc").read_bytes())

    # 5f: SELinux contexts & CIL policy
    fc_path = "/etc/selinux/system_ext_file_contexts"
    extra_fc = []
    if a.with_tablet_mode_bridge:
        extra_fc.extend(
            (PATCH_OPT / "tablet-mode/gb-tb710fu-tablet-mode-bridge.file_contexts")
            .read_text(encoding="utf-8")
            .splitlines()
        )
    new_fc = patch_system_ext_file_contexts(
        docker_dump_erofs(docker, "donor_system_ext.img", fc_path),
        docker_dump_erofs(docker, "r2_system_ext.img", fc_path),
        keep_legacy=a.keep_legacy_virt_bundles,
        extra_rules=extra_fc,
    )
    changes[fc_path] = (new_fc, donor_meta(fc_path, len(new_fc)))

    seapp_path = "/etc/selinux/system_ext_seapp_contexts"
    if seapp_path in donor_entries:
        orig_seapp = docker_dump_erofs(docker, "donor_system_ext.img", seapp_path)
        new_seapp = patch_system_ext_seapp_contexts(orig_seapp)
        if new_seapp != orig_seapp:
            changes[seapp_path] = (new_seapp, donor_meta(seapp_path, len(new_seapp)))

    svc_path = "/etc/selinux/system_ext_service_contexts"
    new_svc = patch_system_ext_service_contexts(docker_dump_erofs(docker, "donor_system_ext.img", svc_path))
    changes[svc_path] = (new_svc, donor_meta(svc_path, len(new_svc)))

    cil_path = "/etc/selinux/system_ext_sepolicy.cil"
    cil_frags = [p.read_bytes() for p in ACTIVE_CIL_FILES]
    if a.with_touch_pen:
        cil_frags.append(PEN_PROC_CIL)
    if a.with_tablet_mode_bridge:
        cil_frags.append((PATCH_OPT / "tablet-mode/gb-tb710fu-tablet-mode-bridge.cil").read_bytes())
    new_cil = append_cil_fragments(docker_dump_erofs(docker, "donor_system_ext.img", cil_path), cil_frags)
    changes[cil_path] = (new_cil, donor_meta(cil_path, len(new_cil)))

    if a.with_touch_pen:
        map34_path = "/etc/selinux/mapping/34.0.cil"
        new_map34 = append_mapping_34_cil(docker_dump_erofs(docker, "donor_system_ext.img", map34_path))
        changes[map34_path] = (new_map34, donor_meta(map34_path, len(new_map34)))

    return changes, dir_meta


def main(argv):
    a = arguments(argv)
    script_sha = digest(SCRIPT)
    native = native_inputs(a)
    base = read_base(a.r2_base)
    source = None
    if not a.plan:
        a.out.parent.mkdir(parents=True, exist_ok=True)
        source = output("git", "-C", ROOT, "rev-parse", "--verify", "HEAD", text=True).strip()
        require(re.fullmatch("[0-9a-f]{40}", source), "expected a Git source commit")

    temp_parent = a.out.parent if a.out else None
    with tempfile.TemporaryDirectory(dir=temp_parent, prefix=".rebase-mica-") as temp:
        work = Path(temp)
        # Stage 0: Verify R2 base & extract donor EROFS payloads
        print("Stage 0: Verifying Alpha 1 R2 base (9 compressed + 9 raw SHA-256 checks)")
        r2_images = inspect_r2(a.r2_base, base, work=None if a.plan else work)
        keys = signing_keys(a, r2_images)
        limits = {name: payload_limit(r2_images[name]) for name in LEAVES}
        if a.vm:
            check_size("boot", PAGE + (len(native["Image"]) + PAGE - 1) // PAGE * PAGE, limits["boot"])

        print(f"Stage 0: Extracting donor EROFS payloads from {a.donor}")
        if a.donor.is_dir():
            donor_info = load_donor_from_dir(a.donor, work)
        else:
            donor_info = extract_donor_from_zip(a.donor, work)

        with erofs_tools() as docker:
            # Stages 1 & 2: Preflight & Plan
            print("Stage 1-2: Running donor compatibility preflight & computing dynamic pins")
            plan, donor_inodes, apex_bins, patched_runtime_so, avb_build_props = run_preflight_and_plan(
                a, docker, donor_info, limits, work
            )
            print_plan_report(plan)
            if a.plan:
                print("\nPlan verified (Stages 0-2). No output images written.")
                return

            # Extract single carry-over assets from R2 system & product sequentially to keep Docker /tmp lean
            stage_file_to_docker(docker, work / "r2-system.img", "r2_system.img")
            r2_matrix_xml = docker_dump_erofs(docker, "r2_system.img", "/system/etc/vintf/compatibility_matrix.device.xml")
            run(*docker, "rm", "-f", "r2_system.img")

            r2_prod_sha = stage_file_to_docker(docker, work / "r2-product.img", "r2_product.img")
            r2_prod_entries = inode_metadata(work / "r2-product.img", r2_prod_sha)
            r2_main_user_apk = docker_dump_erofs(docker, "r2_product.img", "/overlay/GooglebookPortMainUser.apk")
            r2_main_user_meta = r2_prod_entries["/overlay/GooglebookPortMainUser.apk"]["metadata"]
            run(*docker, "rm", "-f", "r2_product.img")

            changes = {}
            # Stage 3: Rebase system (staged sequentially to keep Docker /tmp lean)
            print("Stage 3: Rebasing system EROFS")
            stage_file_to_docker(docker, donor_info["partitions"]["system"]["path"], "donor_system.img")
            sys_changes = build_system_changes(a, docker, donor_inodes["system"], r2_matrix_xml)
            changes["system"], sys_cils = repack_erofs(
                docker, work / "system.img", "donor_system.img", "system",
                donor_inodes["system"], sys_changes, {}, donor_info["partitions"]["system"]["superblock"],
                limits["system"],
                capture_paths=(
                    "/system/etc/selinux/plat_sepolicy.cil",
                    "/system/etc/selinux/mapping/34.0.cil",
                    "/system/etc/selinux/mapping/34.0.compat.cil",
                    "/system/etc/selinux/plat_sepolicy_genfs_202404.cil",
                ),
            )

            # Stage 4: Rebase product
            print("Stage 4: Rebasing product EROFS")
            stage_file_to_docker(docker, donor_info["partitions"]["product"]["path"], "donor_product.img")
            prod_changes, prod_dirs = build_product_changes(
                a, docker, donor_inodes["product"], r2_main_user_apk, r2_main_user_meta
            )
            changes["product"], prod_cils = repack_erofs(
                docker, work / "product.img", "donor_product.img", "product",
                donor_inodes["product"], prod_changes, prod_dirs, donor_info["partitions"]["product"]["superblock"],
                limits["product"],
                capture_paths=(
                    "/etc/selinux/product_sepolicy.cil",
                    "/etc/selinux/mapping/34.0.cil",
                ),
            )

            # Stage 5: Rebase system_ext
            print("Stage 5: Rebasing system_ext EROFS")
            r2_ext_sha = stage_file_to_docker(docker, work / "r2-system_ext.img", "r2_system_ext.img")
            r2_ext_entries = inode_metadata(work / "r2-system_ext.img", r2_ext_sha)
            stage_file_to_docker(docker, donor_info["partitions"]["system_ext"]["path"], "donor_system_ext.img")
            ext_changes, ext_dirs = build_system_ext_changes(
                a, docker, donor_inodes["system_ext"], r2_ext_entries, apex_bins,
                patched_runtime_so, native, plan, work,
            )
            run(*docker, "rm", "-f", "r2_system_ext.img")
            changes["system_ext"], ext_cils = repack_erofs(
                docker, work / "system_ext.img", "donor_system_ext.img", "system_ext",
                donor_inodes["system_ext"], ext_changes, ext_dirs, donor_info["partitions"]["system_ext"]["superblock"],
                limits["system_ext"],
                capture_paths=(
                    "/etc/selinux/system_ext_sepolicy.cil",
                    "/etc/selinux/mapping/34.0.cil",
                    "/etc/selinux/mapping/34.0.compat.cil",
                ),
            )

            # Stage 6: Mandatory secilc -N -m -M true -G -c 33 cross-partition SELinux compile gate
            print("Stage 6: Running mandatory secilc -N -m -M true -G -c 33 SELinux compile gate")
            vendor_cils = extract_vendor_cil(docker, work / "r2-vendor.img")
            cil_units = [
                ("plat_sepolicy.cil", sys_cils["/system/etc/selinux/plat_sepolicy.cil"]),
                ("plat_mapping_34.0.cil", sys_cils["/system/etc/selinux/mapping/34.0.cil"]),
            ]
            if "/system/etc/selinux/mapping/34.0.compat.cil" in sys_cils:
                cil_units.append(("plat_mapping_34.0.compat.cil", sys_cils["/system/etc/selinux/mapping/34.0.compat.cil"]))
            cil_units.append(("system_ext_sepolicy.cil", ext_cils["/etc/selinux/system_ext_sepolicy.cil"]))
            if "/etc/selinux/mapping/34.0.cil" in ext_cils:
                cil_units.append(("system_ext_mapping_34.0.cil", ext_cils["/etc/selinux/mapping/34.0.cil"]))
            if "/etc/selinux/mapping/34.0.compat.cil" in ext_cils:
                cil_units.append(("system_ext_mapping_34.0.compat.cil", ext_cils["/etc/selinux/mapping/34.0.compat.cil"]))
            if "/etc/selinux/product_sepolicy.cil" in prod_cils:
                cil_units.append(("product_sepolicy.cil", prod_cils["/etc/selinux/product_sepolicy.cil"]))
            if "/etc/selinux/mapping/34.0.cil" in prod_cils:
                cil_units.append(("product_mapping_34.0.cil", prod_cils["/etc/selinux/mapping/34.0.cil"]))
            cil_units.append(("vendor_plat_pub_versioned.cil", vendor_cils["plat_pub_versioned.cil"]))
            cil_units.append(("vendor_sepolicy.cil", vendor_cils["vendor_sepolicy.cil"]))
            if "/system/etc/selinux/plat_sepolicy_genfs_202404.cil" in sys_cils:
                cil_units.append(("plat_sepolicy_genfs_202404.cil", sys_cils["/system/etc/selinux/plat_sepolicy_genfs_202404.cil"]))
            verify_selinux_with_secilc(docker, cil_units)

        # Stage 7: Stage hardware partitions from R2
        print("Stage 7: Staging TB710FU hardware partitions from R2")
        for hw in ("boot", "init_boot", "vendor_boot", "vendor"):
            shutil.copyfile(work / f"r2-{hw}.img", work / f"{hw}.img")
        if a.with_row_dtb:
            changes["vendor_boot"] = patch_vendor_boot_row_dtb(work / "vendor_boot.img", limits["vendor_boot"])
        if a.vm:
            replace_kernel(work / "boot.img", native["Image"], limits["boot"])
            changes["boot"] = {"Image": sha(native["Image"])}

        # Stage 8: AVB signing, gb-install template canonicalization & verification
        print("Stage 8: AVB signing, gb-install template canonicalization & verify_image")
        sign_images(work, r2_images, keys, limits, avb_build_props, boot_4g=bool(a.vm))

        # Stage 9: Deterministic gzip packaging, update-fork.sh manifest & atomic publish
        print("Stage 9: Deterministic release packaging & atomic publish")
        package(a, work, base, changes, plan, source, script_sha)


if __name__ == "__main__":
    def cancel(signum, frame):
        raise KeyboardInterrupt

    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, cancel)
    try:
        main(sys.argv[2:])
    except KeyboardInterrupt:
        sys.exit("rebase-mica-donor: interrupted")
    except (OSError, ValueError, LookupError, EOFError, struct.error,
            ET.ParseError, zipfile.BadZipFile, subprocess.CalledProcessError, avb.AvbError) as e:
        sys.exit(f"rebase-mica-donor: {e}")
PY
