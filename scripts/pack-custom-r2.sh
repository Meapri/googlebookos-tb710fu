#!/usr/bin/env bash
# Offline, slot-A TB710FU release packager. No device transport or flash commands.
set -euo pipefail
umask 077
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export LC_ALL=C GIT_NO_REPLACE_OBJECTS=1
exec python3 -IBu - "$0" "$@" <<'PY'
"""Repack the exact Alpha 1 R2 templates. Device personalization is still required."""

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

SCRIPT = Path(sys.argv[1] if __name__ == "__main__" else __file__).resolve()
ROOT = SCRIPT.parents[1]
PATCH = ROOT / "patches/tb710fu/peripherals"
AVB = ROOT / "third_party/avb/avbtool.py"
AVB_SHA = "e5a664a38db623da00f080219bc0ee60a640a9dc4a872803616fae4938ac749b"
R2_ID = "googlebookos-tb710fu-alpha1-r2-device-20261021"
R2_SUMS = "f2e5e58fe36f4c18167ce6fabc33a729d93251bfae6b35444f4477f7998d7c04"
PARENTS = {"vbmeta": ("init_boot", "vendor_boot", "vendor"),
           "vbmeta_system": ("system", "product", "system_ext")}
LEAVES = ("boot", *PARENTS["vbmeta"], *PARENTS["vbmeta_system"])
FILESYSTEMS = {"boot": "Android boot v4", "init_boot": "Android init_boot v4",
               "vendor_boot": "Android vendor_boot v4", "vendor": "ext4",
               "system": "EROFS", "system_ext": "EROFS", "product": "EROFS",
               "vbmeta": "AVB0", "vbmeta_system": "AVB0"}
CHAIN = {"recovery": 1, "vbmeta_system": 2, "boot": 3}
BT = ("a2dp", "le-profiles", "le-offload")
ROW_DTB_OFFSET = 8_687_616
ROW_DTB_SIZE = 3_243_613
ROW_REGION_OFFSETS = (200, 470_502, 1_069_856, 1_540_162, 2_057_388, 2_652_748)
RUNTIME = "/gb-virt-bin-runtime-v1"
LIBS = "/lib64/gb-runtime-v1"
RENDERER = "libvirglrenderer.so"
MIB = 1024 * 1024
PAGE = 4096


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


def arguments(argv):
    p = argparse.ArgumentParser(prog="scripts/pack-custom-r2.sh", description=__doc__, allow_abbrev=False)
    p.add_argument("--base-release", required=True, type=Path, metavar="DIR", help="unmodified Alpha 1 R2")
    p.add_argument("--out", type=Path, metavar="NEW_DIR", help="required for a build, must not exist")
    p.add_argument("--plan", "--dry-run", action="store_true",
                   help="stream and verify all nine templates without writing images or using Docker")
    p.add_argument("--with-peripherals", action="store_true",
                   help="17ef:6271 KL + IDC and 17ef:61a1 button KL")
    p.add_argument("--with-bluetooth", action="store_true", help="A2DP and LE Audio profiles/offload only")
    p.add_argument("--with-row-dtb", action="store_true",
                   help="restore ROW region_country in all 6 vendor_boot DTBs (18 bytes) for global ROW tablets")
    p.add_argument("--with-landscape-boot", action="store_true",
                   help="rotate bootanimation to landscape and unlock SetupWizard rotation")
    p.add_argument("--with-offline-oobe", action="store_true",
                   help="allow offline OOBE setup without donor OTA network lock")
    p.add_argument("--block-donor-ota", action="store_true",
                   help="disable update_engine auto-start, hide OS update UI, and disable GMS/SUW donor OTA components")
    p.add_argument("--with-virglrenderer", type=Path, metavar="LIBVIRGLRENDERER.SO")
    p.add_argument("--with-4g-vm", dest="vm", nargs=3, type=Path, metavar=("IMAGE", "CROSVM", "ADAPTER"),
                   help="indivisible 4096 MiB bundle, crosvm must include the matching shim")
    p.add_argument("--root-key", type=Path, help="R2 AOSP testkey_rsa4096.pem")
    p.add_argument("--system-key", type=Path, help="R2 AOSP testkey_rsa2048.pem")
    p.add_argument("--version", type=int, help="fork version (default 2, renderer 3, 4 GiB 4)")
    p.add_argument("--min-version", type=int, default=1, help="minimum compatible port version (default 1)")
    options = [opt.split("=", 1)[0] for opt in argv if opt.startswith("--")]
    if len(set(options)) != len(options):
        p.error("repeated option")
    a = p.parse_args(argv)
    if not a.plan and not a.out:
        p.error("--out is required unless --plan is used")
    if not a.plan and not any((a.with_peripherals, a.with_bluetooth, a.with_row_dtb,
                               a.with_landscape_boot, a.with_offline_oobe, a.block_donor_ota,
                               a.with_virglrenderer, a.vm)):
        p.error("choose at least one --with-* option for a custom release")
    if a.version is None:
        a.version = 4 if a.vm else 3 if a.with_virglrenderer else 2
    if not (2 <= a.version < 2**64 and 1 <= a.min_version <= a.version):
        p.error("require 2 <= --version < 2^64 and 1 <= --min-version <= --version")
    require(not a.base_release.is_symlink() and a.base_release.is_dir(),
            "--base-release must be a real directory")
    a.base_release = a.base_release.resolve(strict=True)
    if a.out:
        require(not os.path.lexists(a.out), f"--out already exists: {a.out}")
        a.out = a.out.resolve()
        require(not os.path.lexists(a.out), f"--out already exists: {a.out}")
        # samefile also catches case aliases on case-insensitive hosts.
        require(not any(p.exists() and p.samefile(a.base_release) for p in (a.out, *a.out.parents)),
                "--out must be outside --base-release")
    return a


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
    # ext2/3 share the magic. R2 vendor also sets EXT4_FEATURE_INCOMPAT_EXTENTS.
    if head[1080:1082] == b"\x53\xef" and struct.unpack_from("<I", head, 1120)[0] & 0x40:
        return "ext4"
    raise ValueError("unknown filesystem or Android header")


def load_avb():
    require(digest(AVB) == AVB_SHA, "expected the installer-pinned AOSP avbtool")
    sys.path.insert(0, str(AVB.parent))
    import avbtool
    return avbtool


avb = load_avb()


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
        self.key = self.blob[aux+h.public_key_offset:aux+h.public_key_offset+h.public_key_size]
        self.algorithm, _ = avb.lookup_algorithm_by_type(h.algorithm_type)
        require(avb.verify_vbmeta_signature(h, self.blob), f"{name}: AVB signature mismatch")
        start = aux + h.descriptors_offset
        self.descriptors = avb.parse_descriptors(self.blob[start:start+h.descriptors_size])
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
    """Keep only a page and the last aligned AVB0, even before GiB of padding."""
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
                blob += block[:65536-len(blob)]
            # All R2 headers are page aligned. Do not assume AVB0 is at EOF.
            if b"AVB0" in block:
                for pos in range(0, size, PAGE):
                    if block[pos:pos+4] == b"AVB0":
                        vb_offset, blob = offset + pos, block[pos:pos+65536]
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


def inspect(base, report, work=None):
    def one(name):
        asset = report["images"][name]
        return scan_archive(base / asset["filename"], name, asset, work / (name + ".img") if work else None)

    images = {}
    with ThreadPoolExecutor(max_workers=3) as pool:
        for meta in pool.map(one, (*PARENTS, *LEAVES)):
            images[meta.name] = meta
            print(meta.describe())
    validate_layout(images, base=True)
    require(images["boot"].cmdline == "gb_vm_pool_mib=2048", "unexpected R2 boot cmdline")
    print("vbmeta@0 -> recovery@1 (retained), vbmeta_system@2, boot@3; all header locations 0")
    for name, children in PARENTS.items():
        print(f"{name} authenticates {', '.join(children)}")
    return images


# These are the dynamic imports of R2's actual runtime/bin/crosvm (also checked
# against the candidate VMM). No firmware or caller-supplied ELF is executed.
VIRGL_API = {"virgl_renderer_" + name for name in """
    cleanup context_destroy submit_cmd resource_import_blob ctx_attach_resource ctx_detach_resource
    context_create_fence init resource_export_blob resource_export_display_blob get_cap_set fill_caps
    force_ctx_0 create_fence poll get_poll_fd resource_create execute resource_attach_iov
    resource_detach_iov resource_unref transfer_write_iov transfer_read_iov resource_set_guest_blob_fd
    resource_create_blob resource_get_map_info resource_get_map_ptr resource_map resource_unmap
    context_create_with_flags context_create
""".split()} | {"virgl_set_log_level", "virgl_set_log_callback"}


def ndk_bin():
    env = os.environ
    sdk = env.get("ANDROID_SDK_ROOT") or env.get("ANDROID_HOME") or (
        Path.home() / ("Library/Android/sdk" if sys.platform == "darwin" else "Android/Sdk"))
    ndk = env.get("ANDROID_NDK_HOME") or env.get("ANDROID_NDK_ROOT") or Path(sdk) / "ndk/27.1.12297006"
    host = "darwin-x86_64" if sys.platform == "darwin" else "linux-x86_64"
    return Path(ndk) / "toolchains/llvm/prebuilt" / host / "bin"


def elf(path, data, role):
    # Stock R2's adapter and mount worker are static AArch64 executables.
    # A renderer or VMM must still be a shared object or Android PIE respectively.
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
            # The mount worker's per-file limit applies only to runtime files.
            # Check the actual padded boot payload again with avbtool's budget.
            regular(path, (96 if role == "Image" else 64) * MIB)
            files[role] = path.read_bytes()
        kernel, vmm, adapter = (files[role] for role in ("Image", "crosvm", "adapter"))
        # The Image header's size includes the zero-initialized kernel data.
        # A boot.img, compressed stream, object file or lone log string is not a kernel.
        require(len(kernel) >= PAGE and kernel[56:60] == b"ARM\x64"
                and struct.unpack_from("<Q", kernel, 16)[0] >= len(kernel)
                and struct.unpack_from("<Q", kernel, 24)[0] & 7 == 2  # little endian, 4 KiB pages
                and b"Linux version 6.1.128" in kernel
                and b"gb-ram-pool-v1: %u MiB exceeds half of RAM; using %u MiB" in kernel,
                "expected the draft ARM64 4 GiB kernel Image")
        info = elf(a.vm[1], vmm, "VMM")
        # ABI v4 itself is shared with R2. Pin the actual 4 GiB shim from the
        # paired native build, not merely the ABI magic or file basename.
        shim_starts = (m.start() - 8 for m in re.finditer(b"DVMUVHSM\x04\0\0\0", vmm) if m.start() >= 8)
        shim_sha = "bbc48b6c1d7eb02df12e7dbc8d0975be36dab5299a96f7842579a1f118897f9b"
        require(sum(sha(vmm[i:i+13215]) == shim_sha for i in shim_starts) == 1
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
        print("4 GiB bundle: kernel + crosvm (embedded 4 GiB shim) + adapter, gb_vm_pool_mib=2048 -> 4096")
    for label, blob in files.items():
        print(f"{label}: {len(blob)} bytes, SHA-256 {sha(blob)}")
    return files


def peripheral_inputs():
    script = PATCH / "render.py"
    for name in ("keyboard.kl.inc", "pen-click.kl.inc", "Vendor_17ef_Product_6271.idc"):
        regular(PATCH / "input" / name, 65536)
    # The original R2 fork exposes only the two KL render modes. Its shared
    # IDC is already a complete file. Newer renderers also validate the IDC.
    if b"--verify" in output(sys.executable, "-IB", script, "--help"):
        run(sys.executable, "-IB", script, "--verify")
        return output(sys.executable, "-IB", script, "pogo-idc")
    data = (PATCH / "input/Vendor_17ef_Product_6271.idc").read_bytes()
    settings = [line.partition(b"#")[0].strip() for line in data.splitlines()]
    require(list(filter(None, settings)) == [b"device.internal = 0"], "unreviewed R2 shared IDC settings")
    return data


def peripheral_files(read, work, shared_idc):
    source = work / "Generic.kl"
    source.write_bytes(read("/system/usr/keylayout/Generic.kl"))
    changes = {}
    for product, mode in (("6271", "keyboard"), ("61a1", "pen-click")):
        stem = "Vendor_17ef_Product_" + product
        changes["/system/usr/keylayout/" + stem + ".kl"] = output(
            sys.executable, "-IB", PATCH / "render.py", mode, source)
    # The pen's BLE button node must not be forced into the touchscreen class.
    idc = "Vendor_17ef_Product_6271.idc"
    changes["/system/usr/idc/" + idc] = shared_idc
    return changes


def _load_product_patches(selected, label="product build.prop"):
    patches = {}
    for name, path in selected:
        regular(path, 65536)
        data = path.read_bytes()
        stats = output("git", "apply", "--no-index", "--numstat", "-", input=data, cwd=ROOT)
        require(re.fullmatch(rb"\d+\t\d+\tproduct/etc/build\.prop\n", stats)
                and data.startswith(b"--- a/product/etc/build.prop\n+++ b/product/etc/build.prop\n@@ "),
                f"unexpected {label} patch: {name}")
        patches[name] = data
    return patches


def bluetooth_inputs():
    return _load_product_patches([(name, PATCH / "bluetooth" / (name + ".patch")) for name in BT], "Bluetooth")


def product_prop_inputs(a):
    patches = bluetooth_inputs() if a.with_bluetooth else {}
    extra = []
    if a.with_offline_oobe:
        extra.append(("oobe-offline", PATCH / "product/oobe-offline.patch"))
    if a.with_landscape_boot:
        extra.append(("landscape-boot", PATCH / "product/landscape-boot.patch"))
    patches.update(_load_product_patches(extra))
    return patches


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
        require(data[pos:pos + 4] == b"PRC\x00",
                f"expected PRC\\0 at vendor_boot DTB offset {rel}")
        data[pos:pos + 3] = b"ROW"
    check_size("vendor_boot", len(data), limit)
    vendor_boot.write_bytes(data)
    return {"dtb_region_country_row": sha(data)}


def donor_ota_system_inputs():
    patches = {}
    for name, target in (
        ("disable-update-engine", "system/etc/init/update_engine.rc"),
        ("hide-software-update-pref", "system/build.prop"),
    ):
        path = PATCH / "system" / (name + ".patch")
        regular(path, 65536)
        data = path.read_bytes()
        stats = output("git", "apply", "--no-index", "--numstat", "-", input=data, cwd=ROOT)
        require(re.fullmatch(rf"\d+\t\d+\t{re.escape(target)}\n".encode(), stats)
                and data.startswith(f"--- a/{target}\n+++ b/{target}\n@@ ".encode()),
                f"unexpected system donor-OTA patch: {name}")
        patches[target] = data
    return patches


def donor_ota_product_xml():
    path = PATCH / "product/gb-tb710fu-block-donor-ota.xml"
    regular(path, 65536)
    data = path.read_bytes()
    require(b"<component-override package=\"com.google.android.gms\">" in data
            and b"SystemUpdateService" in data,
            "invalid donor-OTA sysconfig component-override XML")
    return data


def system_files(read, work, spec):
    changes = {}
    if spec.get("shared_idc") is not None:
        changes.update(peripheral_files(read, work, spec["shared_idc"]))
    sys_patches = spec.get("sys_patches") or {}
    if sys_patches:
        env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
        for rel_target, data in sys_patches.items():
            image_path = "/" + rel_target
            local = work / "sys-patch" / rel_target
            local.parent.mkdir(parents=True, exist_ok=True)
            original = read(image_path)
            local.write_bytes(original)
            cmd = ("git", "apply", "--no-index", "--whitespace=error", f"--include={rel_target}")
            run(*cmd, "--check", "-", input=data, cwd=work / "sys-patch", env=env)
            run(*cmd, "-", input=data, cwd=work / "sys-patch", env=env)
            updated = local.read_bytes()
            require(updated != original, f"patch did not change {image_path}")
            changes[image_path] = updated
    return changes


def product_files(read, work, spec):
    changes = {}
    if spec.get("prop_patches"):
        changes.update(bluetooth_files(read, work, spec["prop_patches"]))
    if spec.get("sysconfig_xml") is not None:
        changes["/etc/sysconfig/gb-tb710fu-block-donor-ota.xml"] = spec["sysconfig_xml"]
    return changes


def bluetooth_files(read, work, patches):
    prop = work / "product/etc/build.prop"
    prop.parent.mkdir(parents=True)
    original = read("/etc/build.prop")
    require(sha(original) == "0688ac46882f7d9fc7e0004b68530c5b88405cc9c52e95e3ead61c4720d5c841",
            "unexpected R2 /product/etc/build.prop")
    prop.write_bytes(original)
    # The work directory can be inside a Git checkout. Ignore ancestor work trees.
    env = dict(os.environ, GIT_CEILING_DIRECTORIES=str(work.parent))
    # The LE patches share one unchanged context line. Apply individually.
    for name, data in patches.items():
        cmd = ("git", "apply", "--no-index", "--whitespace=error", "--include=product/etc/build.prop")
        run(*cmd, "--check", "-", input=data, cwd=work, env=env)
        before = prop.read_bytes()
        run(*cmd, "-", input=data, cwd=work, env=env)
        require(prop.read_bytes() != before, f"patch did not change build.prop: {name}")
    return {"/etc/build.prop": prop.read_bytes()}


def compile_worker(work, inventory):
    """Rebuild the verifier with new pins in a private source copy, never in the checkout."""
    linker = ndk_bin() / "aarch64-linux-android35-clang"
    require(linker.is_file(), "Android NDK r27b required to rebuild gb-terminal-mount")
    tree = work / "worker"
    tree.mkdir()
    for name in ("Cargo.toml", "Cargo.lock"):
        shutil.copyfile(ROOT / name, tree / name)
    # Do not recurse into staged images even if --out is inside the checkout.
    shutil.copytree(ROOT / "crates", tree / "crates",
                    ignore=shutil.ignore_patterns(".pack-r2-*", "target", ".git", "__pycache__"))
    source = tree / "crates/gb-boot-logger/examples/terminal_mount_worker.rs"
    text = source.read_text()
    for label, kind, value in (("RUNTIME_INVENTORY", "&str", '"' + sha(inventory) + '"'),
                               ("RUNTIME_INVENTORY_BYTES", "u64", len(inventory))):
        text, count = re.subn(rf"^const {label}: {kind} = [^;]+;$", f"const {label}: {kind} = {value};",
                              text, flags=re.M)
        require(count == 1, f"cannot update {label} in staged worker")
    source.write_text(text)
    env = dict(os.environ, CARGO_TARGET_DIR=str(tree / "target"),
               CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=str(linker),
               CARGO_ENCODED_RUSTFLAGS="\x1f".join((
                   f"--remap-path-prefix={tree}=.", "-C", "strip=symbols",
                   "-C", "target-feature=+crt-static", "-C", "link-arg=-Wl,-z,max-page-size=65536",
                   "-C", "link-arg=-Wl,--build-id=sha1")))
    run("cargo", "+1.100.1", "build", "--locked", "--quiet", "--release", "-p", "gb-boot-logger",
        "--target", "aarch64-linux-android", "--example", "terminal_mount_worker", cwd=tree, env=env)
    binary = tree / "target/aarch64-linux-android/release/examples/terminal_mount_worker"
    blob = binary.read_bytes()
    elf(binary, blob, "worker")
    require(sha(inventory).encode() in blob, "new bundle hash absent from mount worker")
    return blob


def runtime_files(read, work, native, hashes):
    changes = {}
    if RENDERER in native:
        for directory in (RUNTIME + "/runtime/lib64", LIBS):
            changes[directory + "/" + RENDERER] = native[RENDERER]
    if "Image" in native:
        changes[RUNTIME + "/runtime/bin/crosvm"] = native["crosvm"]
        changes[RUNTIME + "/crosvm"] = native["adapter"]

    def inventory(directory, original_sha):
        path = directory + "/bundle.sha256"
        old = read(path)
        require(sha(old) == original_sha, f"unexpected R2 bundle inventory: {path}")
        entries = {}
        for line in old.decode("ascii").splitlines():
            checksum, size, relative = line.split(" ")
            item = directory + "/" + relative
            require(hashes[item] == checksum and relative not in entries, f"R2 bundle mismatch: {item}")
            if item in changes:
                checksum, size = sha(changes[item]), str(len(changes[item]))
            require(0 < int(size) <= 64 * MIB, f"bundle file exceeds size limit: {item}")
            entries[relative] = (checksum, size)
        require({directory + "/" + k for k in entries} == {
            p for p in hashes if p.startswith(directory + "/") and p != path
        }, f"missing or extra files in {directory}")
        changes[path] = "".join(f"{h} {n} {p}\n" for p, (h, n) in entries.items()).encode()
        require(len(changes[path]) <= 32768, f"bundle inventory exceeds limit: {directory}")
        return entries

    main = inventory(RUNTIME, "e29798ac69a9dc1b8d829075c996a29e335f8ddb34c17cc3ed229dbd2e339f85")
    libs = inventory(LIBS, "18ae396d0eacfaf16fc595f66607f926d8287ea9cc1bde15e67022913045df39")
    require(list(libs.items()) == [(p[14:], value) for p, value in main.items() if p.startswith("runtime/lib64/")],
            "runtime and private renderer inventories differ")
    changes["/bin/gb-terminal-mount"] = compile_worker(work, changes[RUNTIME + "/bundle.sha256"])
    return changes


# Build from stdin with no checkout or firmware in the Docker build context.
# Only the EROFS payload and a metadata-bearing PAX overlay enter the container.
DOCKERFILE = b"""FROM debian:trixie-slim@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends erofs-utils=1.8.6-1 && rm -rf /var/lib/apt/lists/*
"""


@contextmanager
def erofs_tools():
    image = output("docker", "build", "-q", "--platform", "linux/arm64", "-", input=DOCKERFILE).decode().strip()
    require(re.fullmatch(r"sha256:[0-9a-f]{64}", image), "expected immutable Docker image ID")
    container = output("docker", "run", "--rm", "-d", "--platform", "linux/arm64", "--network", "none",
                       "--cap-drop=ALL", "--security-opt=no-new-privileges", "--user", "65534:65534",
                       "-w", "/tmp", image, "sleep", "8h").decode().strip()
    try:
        yield ("docker", "exec", "-i", container)
    finally:
        run("docker", "rm", "-f", container, stdout=subprocess.DEVNULL)


def inode_metadata(path, checksum):
    # Reuse the repository's bounded EROFS reader for raw xattrs, including
    # non-UTF-8 security.capability. A host extraction would lose this data.
    return json.loads(output("cargo", "run", "--locked", "--quiet", "--release", "-p", "gb-image",
                             "--example", "inode_metadata", "--", path, checksum, "/", cwd=ROOT))


def content_hashes(docker, entries):
    # No mounted images and no host filesystem traversal through Android symlinks.
    # --cat on a symlink returns its target string. Check every file, not only patches.
    names = sorted(p for p, entry in entries.items() if not stat.S_ISDIR(entry["metadata"]["mode"]))
    ids = "".join(str(entries[p]["nid"]) + "\n" for p in names)
    command = """while read -r nid; do
        dump.erofs --cat --nid="$nid" fs.img </dev/null | sha256sum
    done"""
    lines = output(*docker, "bash", "-euo", "pipefail", "-c", command, input=ids.encode()).decode().splitlines()
    require(len(lines) == len(names) and all(re.fullmatch(r"[0-9a-f]{64}  -", line) for line in lines),
            "incomplete EROFS content inventory")
    return {p: line[:64] for p, line in zip(names, lines)}


def overlay(entries, changes):
    expected = {p: e["metadata"] for p, e in entries.items()}
    paths = set()
    for path, data in changes.items():
        reference = path
        if path.startswith("/system/usr/"):
            require(path not in entries, f"R2 already has {path}")
            reference = ("/system/usr/keylayout/Generic.kl" if path.endswith(".kl")
                         else "/system/usr/idc/Vendor_004c_Product_0265.idc")
        elif path == "/etc/sysconfig/gb-tb710fu-block-donor-ota.xml":
            require(path not in entries, f"R2 already has {path}")
            reference = "/etc/sysconfig/google.xml"
        meta = expected[reference]
        require(stat.S_ISREG(meta["mode"]) and meta["nlink"] == 1 and data, f"invalid replacement: {path}")
        expected[path] = dict(meta, size=len(data))
        paths.add(path)
        paths.update(str(parent) for parent in Path(path).parents)
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as archive:
        for path in sorted(paths):
            m = expected[path]
            require(not m["mtime_nsec"] and "security.selinux" in m["xattrs"],
                    f"missing SELinux context or unsupported timestamp: {path}")
            item = tarfile.TarInfo(path[1:] or ".")
            item.uid, item.gid, item.mode, item.mtime = m["uid"], m["gid"], stat.S_IMODE(m["mode"]), m["mtime"]
            item.pax_headers = {"SCHILY.xattr." + k: bytes(v).decode("utf-8", "surrogateescape")
                                for k, v in sorted(m["xattrs"].items())}
            if path in changes:
                item.size = len(changes[path])
                archive.addfile(item, io.BytesIO(changes[path]))
            else:
                require(stat.S_ISDIR(m["mode"]), f"not a directory: {path}")
                item.type = tarfile.DIRTYPE
                archive.addfile(item)
    return buf.getvalue(), expected


def check_tree(original, expected, actual, changes):
    require(expected.keys() == actual.keys(), "unexpected EROFS namespace change")
    for path, meta in expected.items():
        got = actual[path]
        if stat.S_ISDIR(meta["mode"]):
            # Directory records may grow as children are added.
            meta = dict(meta, size=got["metadata"]["size"])
        elif path not in changes:
            require(original[path]["nid"] == got["nid"], f"retained inode changed: {path}")
        require(meta == got["metadata"], f"EROFS ownership/mode/mtime/links/size/xattrs changed: {path}")


def edit_erofs(docker, work, name, inputs, limit):
    path = work / (name + ".img")
    checksum = digest(path)
    print(f"{name}: reading EROFS metadata and contents")
    original = inode_metadata(path, checksum)
    with path.open("rb") as f:
        sb = f.read(PAGE)[1024:]
    require(sb[12] == 12, "expected 4 KiB EROFS blocks")
    stamp = struct.unpack_from("<Q", sb, 24)[0]
    filesystem_uuid = uuid.UUID(bytes=sb[48:64])
    # Use tar streams, never a Docker or Colima bind mount.
    with subprocess.Popen([*docker, "tar", "--no-same-owner", "-xf", "-"], stdin=subprocess.PIPE) as proc:
        with proc.stdin, tarfile.open(mode="w|", fileobj=proc.stdin, bufsize=MIB) as archive:
            archive.add(path, arcname="fs.img", recursive=False)
        require(proc.wait() == 0, f"{name}: could not stage EROFS image")
    require(output(*docker, "sha256sum", "fs.img").decode().split()[0] == checksum, "EROFS transfer mismatch")
    hashes = content_hashes(docker, original)

    def read(image_path):
        data = output(*docker, "dump.erofs", "--cat", "--path=" + image_path, "fs.img")
        require(hashes[image_path] == sha(data), f"EROFS read mismatch: {image_path}")
        return data

    if name == "system":
        changes = system_files(read, work, inputs)
    elif name == "product":
        changes = product_files(read, work, inputs)
    else:
        changes = runtime_files(read, work, inputs, hashes)
    payload, expected = overlay(original, changes)
    run(*docker, "sh", "-ec", "cat > changes.tar", input=payload)
    run(*docker, "mkfs.erofs", "--incremental=data", "--tar=f", "--mkfs-time", "--uid-offset=0",
        "--workers=1", f"-T{stamp}", "--preserve-mtime", "--ovlfs-strip=0", "-b4096", f"-U{filesystem_uuid}",
        "-zlz4hc,level=9", "fs.img", "changes.tar")
    size = int(output(*docker, "stat", "-c", "%s", "fs.img"))
    check_size(name, size, limit)
    run(*docker, "fsck.erofs", "--extract", "fs.img")
    new_hash = output(*docker, "sha256sum", "fs.img").decode().split()[0]
    with path.open("wb") as target:
        run(*docker, "cat", "fs.img", stdout=target)
    require(path.stat().st_size == size and digest(path) == new_hash, "rebuilt EROFS transfer mismatch")
    with path.open("rb") as f:
        after = f.read(PAGE)[1024:]
    # Preserve R2's features, block geometry, creation time, UUID and compression.
    require(all(sb[i:j] == after[i:j] for i, j in ((8, 14), (24, 36), (48, 88))),
            f"{name}: EROFS superblock features changed")
    rebuilt = inode_metadata(path, new_hash)
    check_tree(original, expected, rebuilt, changes)
    changed = {path: sha(data) for path, data in changes.items()}
    require(content_hashes(docker, rebuilt) == {**hashes, **changed}, f"{name}: decoded EROFS content differs")
    run(*docker, "rm", "fs.img", "changes.tar")
    print(f"{name}: {len(rebuilt)} entries verified including SELinux/capabilities, {len(changed)} staged files")
    return changed


def check_size(name, actual, bound, *, exact=False):
    require(0 < actual <= bound, f"{name}: {actual} bytes exceeds partition/AVB budget {bound}")
    require(actual % PAGE == 0 and (not exact or actual == bound),
            f"{name}: size/alignment mismatch ({actual}, expected {bound})")


def replace_kernel(boot, kernel, limit):
    with boot.open("rb") as f:
        header = bytearray(f.read(PAGE))
    require(filesystem(header) == "Android boot v4" and header[44:1580].rstrip(b"\0") == b"gb_vm_pool_mib=2048"
            and header[12:16] == header[1580:1584] == bytes(4), "expected kernel-only R2 boot v4 with 2048")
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


def signing_keys(a, images):
    directory = a.base_release.parent.parent / "keys"
    keys = {"vbmeta": a.root_key or directory / "testkey_rsa4096.pem",
            "vbmeta_system": a.system_key or directory / "testkey_rsa2048.pem"}
    for name, key in keys.items():
        if a.plan and not (a.root_key if name == "vbmeta" else a.system_key):
            continue
        regular(key, 16384)
        require(avb.RSAPublicKey(str(key.resolve())).encode() == images[name].key,
                f"wrong development key for {name}")
    return keys


def read_signed(path, meta):
    check_size(meta.name, path.stat().st_size, meta.size, exact=True)
    with path.open("rb") as f:
        prefix = f.read(PAGE)
        f.seek(-64, os.SEEK_END)
        tail = f.read(64)
        offset = 0 if meta.name in PARENTS else avb.AvbFooter(tail).vbmeta_offset
        f.seek(offset)
        return Metadata(meta.name, prefix, meta.size, offset, f.read(65536), tail)


def sign_images(work, images, keys, limits, changed):
    """Refresh every leaf, including R2's six algorithm-NONE leaves.

    The installer reads signed metadata on all nine, then re-signs only three.
    Include the original parent FIRST so avbtool substitutes the regenerated
    descriptors by name while retaining properties and untouched partitions.
    """
    final = {}
    for name in (*LEAVES, *PARENTS):
        orig = images[name]
        parent = signer(name)
        key = keys[parent].resolve()
        common = ("--algorithm", images[parent].algorithm, "--key", key,
                  "--rollback_index", "0", "--rollback_index_location", "0", "--flags", "0")
        path = work / (name + ".img")
        if name in LEAVES:
            check_size(name, path.stat().st_size, limits[name])
            desc = orig.children[name]
            props = [arg for d in orig.props for arg in ("--prop", d.key + ":" + d.value.decode())]
            run(*avb_cmd(*footer_args(orig), "--partition_name", name, "--image", path,
                         "--salt", desc.salt.hex(), *common, *props))
        else:
            template = work / (name + ".original")
            path.rename(template)
            include = ["--include_descriptors_from_image", template]
            for child in PARENTS[name]:
                include.extend(("--include_descriptors_from_image", work / (child + ".img")))
            run(*avb_cmd("make_vbmeta_image", "--output", path, "--padding_size", str(orig.size),
                         *common, *include))
        if name in (*PARENTS, "boot"):
            # Exercise the exact installer re-signing and descriptor/payload checks.
            canonical = work / (name + ".canonical")
            run("cargo", "run", "--release", "--quiet", "--locked", "-p", "gb-installer", "--bin",
                "gb-install", "--", "template", "--image", path, "--output", canonical,
                "--key", key, "--avbtool", AVB, "--python", sys.executable, cwd=ROOT)
            canonical.replace(path)
        meta = read_signed(path, orig)
        require(meta.key == images[parent].key, f"{name}: signing key changed")
        if name in LEAVES:
            run(*avb_cmd("verify_image", "--image", path, "--key", key))
            require([d.encode() for d in meta.props] == [d.encode() for d in orig.props]
                    and meta.children[name].salt == orig.children[name].salt, f"{name}: properties or salt changed")
            if name not in changed:
                require(meta.children[name].encode() == orig.children[name].encode(),
                        f"unmodified {name} descriptor changed")
        else:
            expected = [final[d.partition_name].children[d.partition_name].encode()
                        if getattr(d, "partition_name", None) in PARENTS[name] else d.encode()
                        for d in orig.descriptors]
            require(sorted(expected) == sorted(d.encode() for d in meta.descriptors),
                    f"{name}: retained descriptor, chain or property changed")
        print("Verified", meta.describe())
        final[name] = meta
    validate_layout(final, base=False)
    require(final["boot"].cmdline == ("gb_vm_pool_mib=4096" if "boot" in changed else "gb_vm_pool_mib=2048"),
            "unexpected final boot command line")


def compress(path, target, size):
    check_size(path.stem, path.stat().st_size, size, exact=True)
    h = hashlib.sha256()
    with path.open("rb") as src, target.open("xb") as f, gzip.GzipFile(
            fileobj=f, mode="wb", compresslevel=6, filename="", mtime=0) as gz:
        for block in iter(lambda: src.read(MIB), b""):
            h.update(block)
            gz.write(block)
        require(src.tell() == size, f"image size changed during compression: {path.name}")
    regular(target, 1_999_999_999)
    return dict(filename=target.name, bytes=target.stat().st_size, sha256=digest(target),
                image_bytes=size, image_sha256=h.hexdigest(), roundtrip_verified=True)


def write_ledger(path, items):
    path.write_text("".join(f"{items[name]}  {name}\n" for name in sorted(items)), encoding="ascii")


def publish(stage, out):
    # os.rename() can clobber a newly-created empty directory. Use an atomic,
    # exclusive rename on both supported hosts, including after a long build.
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        result = libc.renamex_np(os.fsencode(stage), os.fsencode(out), 4)  # RENAME_EXCL
    elif sys.platform.startswith("linux"):
        result = libc.renameat2(-100, os.fsencode(stage), -100, os.fsencode(out), 1)  # RENAME_NOREPLACE
    else:
        raise ValueError("exclusive release publication requires macOS or Linux")
    if result:
        raise OSError(ctypes.get_errno(), "could not publish without replacing --out", str(out))


def package(a, work, base, changes, source, pack_sha):
    stage = work / "release"
    stage.mkdir()
    print("Creating deterministic gzip archives")

    def archive(name):
        return name, compress(work / (name + ".img"), stage / (name + ".img.gz"),
                              base["images"][name]["image_bytes"])

    with ThreadPoolExecutor(max_workers=3) as pool:
        images = dict(pool.map(archive, sorted(FILESYSTEMS)))
    raw = {name + ".img": item["image_sha256"] for name, item in images.items()}
    write_ledger(stage / "IMAGES_SHA256SUMS", raw)
    metadata = base["metadata"]
    # Do not inherit historical runtime claims or the stock validation report.
    report = dict(schema_version=1, id=f"tb710fu-r2-v{a.version}-{digest(stage / 'IMAGES_SHA256SUMS')[:12]}",
                  device="TB710FU", source_commit=source, status="images_packaged_and_roundtrip_verified",
                  images=images, firmware_flashed=False, clean_install_tested_by_packager=False,
                  metadata=dict(target_stock_fingerprint=metadata["target_stock_fingerprint"],
                                supported_slots=["a"], preserve_partitions=metadata["preserve_partitions"],
                                installation=dict(transport="edl_only", requires_device_personalization=True,
                                                  automatic_reset=False),
                                avb=metadata["avb"], distribution=metadata["distribution"],
                                base_release=R2_ID, base_sha256sums=R2_SUMS,
                                pack_script_sha256=pack_sha, changed_files_sha256=changes,
                                vm_pool_mib=4096 if a.vm else 2048, runtime_verified=False))
    (stage / "manifest.json").write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="ascii")
    write_ledger(stage / "SHA256SUMS", {p.name: digest(p) for p in stage.iterdir()})
    # The Rust channel implementation re-decodes every archive, checks both
    # ledgers, the raw sizes, AVB geometry and parent descriptors BEFORE adding
    # fork-update.json. Never publish a partially verified staging directory.
    run(ROOT / "scripts/update-fork.sh", "manifest", stage, str(a.version), str(a.min_version), cwd=ROOT)
    pin = digest(stage / "fork-update.json")
    publish(stage, a.out)
    print(f"Release {a.out}\nfork-update.json SHA-256 {pin}\nPer-device prepare required. No device accessed.")


def main(argv):
    a = arguments(argv)
    pack_sha = digest(SCRIPT)
    native = native_inputs(a)
    edits = {}
    system_spec = {}
    if a.with_peripherals:
        system_spec["shared_idc"] = peripheral_inputs()
        print("system: 17ef:6271 keyboard KL + shared IDC, 17ef:61a1 BLE pen button KL")
    if a.block_donor_ota:
        system_spec["sys_patches"] = donor_ota_system_inputs()
        print("system: disable update_engine auto-enable and hide Settings OS update preference")
    if system_spec:
        edits["system"] = system_spec
    product_spec = {}
    product_patches = product_prop_inputs(a)
    if product_patches:
        product_spec["prop_patches"] = product_patches
        print("product: " + ", ".join(product_patches))
    if a.block_donor_ota:
        product_spec["sysconfig_xml"] = donor_ota_product_xml()
        print("product: add /etc/sysconfig/gb-tb710fu-block-donor-ota.xml component-override")
    if product_spec:
        edits["product"] = product_spec
    if a.with_row_dtb:
        print("vendor_boot: restore ROW region_country in 6 DTBs (18 bytes)")
    if native:
        edits["system_ext"] = native
        print("system_ext: update runtime, both bundle inventories and gb-terminal-mount")
    base = read_base(a.base_release)
    if not a.plan:
        a.out.parent.mkdir(parents=True, exist_ok=True)
        source = output("git", "-C", ROOT, "rev-parse", "--verify", "HEAD", text=True).strip()
        require(re.fullmatch("[0-9a-f]{40}", source), "expected a Git source commit")
    print("Inspecting pinned Alpha 1 R2, 9 compressed + 9 raw SHA-256 checks")
    with (nullcontext() if a.plan else tempfile.TemporaryDirectory(dir=a.out.parent, prefix=".pack-r2-")) as temp:
        work = Path(temp) if temp else None
        images = inspect(a.base_release, base, work)
        keys = signing_keys(a, images)
        limits = {name: payload_limit(images[name]) for name in LEAVES}
        for name, limit in limits.items():
            check_size(name, images[name].payload, limit)
            print(f"{name:14} AVB payload limit {limit:10} bytes")
        if a.vm:
            check_size("boot", PAGE + (len(native["Image"]) + PAGE - 1) // PAGE * PAGE, limits["boot"])
        print("Re-sign all nine templates at index 0. The installer personalizes vbmeta, vbmeta_system and boot.")
        if a.plan:
            print("Plan verified (9/9). No output images written. Final EROFS fit is checked during the build.")
            return
        changes = {}
        if edits:
            with erofs_tools() as docker:
                for name, inputs in edits.items():
                    changes[name] = edit_erofs(docker, work, name, inputs, limits[name])
        if a.with_row_dtb:
            changes["vendor_boot"] = patch_vendor_boot_row_dtb(work / "vendor_boot.img", limits["vendor_boot"])
        if a.vm:
            replace_kernel(work / "boot.img", native["Image"], limits["boot"])
            changes["boot"] = {"Image": sha(native["Image"])}
        sign_images(work, images, keys, limits, changes)
        package(a, work, base, changes, source, pack_sha)


if __name__ == "__main__":
    def cancel(signum, frame):
        raise KeyboardInterrupt

    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, cancel)
    try:
        main(sys.argv[2:])
    except KeyboardInterrupt:
        sys.exit("pack-custom-r2: interrupted")
    except (OSError, ValueError, LookupError, EOFError, struct.error, subprocess.CalledProcessError, avb.AvbError) as e:
        sys.exit(f"pack-custom-r2: {e}")
PY
