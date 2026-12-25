#!/usr/bin/env bash
# Build the Terminal VMM in a disposable Linux arm64 container, including its ABI v4 shim.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export LC_ALL=C GIT_NO_REPLACE_OBJECTS=1

# No bind mounts. Input is a tar stream, stdout is reserved for verified artifacts.
build_inside() {
    exec 3>&1 >&2
    cd /work
    tar --no-same-owner -xf -
    export DEBIAN_FRONTEND=noninteractive RUSTUP_TOOLCHAIN=1.100.1
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends clang-16 libclang1-16 lld-16 \
        protobuf-compiler libwayland-bin wayland-protocols erofs-utils >/dev/null
    rustup target add aarch64-unknown-none-softfloat aarch64-linux-android

    # Platform-only APIs (including __android_log_close) are absent from public NDK stubs.
    fsck.erofs --extract=/work/images/sys images/system.img
    cp images/sys/system/lib64/lib{base,binder_ndk,c++,cap,cutils,log,minijail,nativewindow,processgroup}.so libs/
    rm -rf images/sys images/system.img
    fsck.erofs --extract=/work/images/ext images/system_ext.img
    cp images/ext/lib64/gb-runtime-v1/lib{gfxstream_backend,vncserver}.so libs/
    if [[ ! -e libs/libvirglrenderer.so ]]; then
        cp images/ext/lib64/gb-runtime-v1/libvirglrenderer.so libs/
    fi
    cp images/ext/gb-virt-bin-runtime-v1/runtime/bin/crosvm r2-vmm
    rm -rf images/ext images/system_ext.img
    sha256sum libs/libvirglrenderer.so
    mkdir out
    cd crosvm
    sha256sum Cargo.{toml,lock} droidvm-shim/Cargo.{toml,lock} >/work/cargo-inputs
    (
        cd droidvm-shim
        cargo test --locked --offline --lib --target aarch64-unknown-linux-gnu
        cargo build --locked --offline --release --bin droidvm-shim --target aarch64-unknown-none-softfloat
        objcopy -O binary target/aarch64-unknown-none-softfloat/release/droidvm-shim \
            ../hypervisor/src/gunyah/shim.bin
    )
    cp hypervisor/src/gunyah/shim.bin /work/out/
    cd /work

    # NDK r27b ships a Linux x86_64 compiler. Use native arm64 Clang/LLD with
    # its Android sysroot, compiler-rt and unwind libraries instead of emulation.
    cat >android-clang <<'CLANG'
#!/bin/bash
exec clang-16 --target=aarch64-linux-android35 --sysroot=/work/ndk/sysroot \
    -resource-dir=/work/ndk/lib/clang/18 -isystem /usr/lib/llvm-16/lib/clang/16/include \
    -fuse-ld=lld-16 --rtlib=compiler-rt --unwindlib=libunwind -Qunused-arguments \
    -L/work/ndk/lib/clang/18/lib/linux/aarch64 -L/work/libs "$@" \
    -lvnc_server_bridge -lvncserver -lcrosvm_android_display_client -lffi -laaudio -llog \
    -lbinder_ndk -lnativewindow -lbase -lcutils -lc++ -ldl -lm \
    '-Wl,--enable-new-dtags,-rpath,$ORIGIN:/system_ext/lib64/gb-runtime-v1:$ORIGIN/../../lib64'
CLANG
    chmod +x android-clang
    cat >libs/libminijail.pc <<'PC'
Name: libminijail
Description: R2 system libminijail
Version: 1
Libs: -L/work/libs -lminijail
Cflags: -I/work/minijail
PC

    # Android.bp static C dependencies. The host supplies only wayland-scanner.
    mkdir obj
    cd obj
    bash ../dep/ffi/gen_ffi_header.sh <../dep/ffi/include/ffi.h.in >ffi_gen.h
    local flags=(-std=gnu11 -O2 -fPIC -ffunction-sections -fdata-sections
                 -I. -I../dep/ffi/linux-arm64 -I../dep/ffi/include)
    ../android-clang "${flags[@]}" -c ../dep/ffi/src/{closures,debug,java_raw_api,prep_cif,raw_api,types}.c \
        ../dep/ffi/src/aarch64/{sysv.S,ffi.c}
    ar rcs ../libs/libffi.a closures.o debug.o java_raw_api.o prep_cif.o raw_api.o types.o sysv.o ffi.o
    wayland-scanner private-code <../dep/wayland/protocol/wayland.xml >wayland-protocol.c
    wayland-scanner client-header <../dep/wayland/protocol/wayland.xml >wayland-client-protocol.h
    ../android-clang "${flags[@]}" -I../dep/wayland -I../dep/wayland/src -c \
        ../dep/wayland/src/{connection,wayland-client,wayland-os,wayland-util}.c wayland-protocol.c
    ar rcs ../libs/libwayland-client.a connection.o wayland-*.o
    ../android-clang -std=gnu11 -O2 -fPIC -I../dep/vnc/include -c \
        ../crosvm/gpu_display/src/{vnc_server_bridge,vnc_h264_rfb}.c
    ar rcs ../libs/libvnc_server_bridge.a vnc_server_bridge.o vnc_h264_rfb.o
    cd /work

    cat >android-rustc <<'RUSTC'
#!/usr/bin/env python3
"""Reproduce the Android.bp cfgs, keeping the upstream Cargo.lock intact."""
import os, subprocess, sys
from pathlib import Path

rustc, *args = sys.argv[1:]
crate = args[args.index("--crate-name") + 1] if "--crate-name" in args else ""
if "aarch64-linux-android" in args:
    # The Android module links the platform renderer directly. Cargo's Linux
    # pkg-config probe asks for virglrenderer >=1.0.0; this fork says 0.10.4.
    # The Cargo virgl_renderer feature forwards only to these crates and gpu.
    if crate in ("crosvm", "devices", "rutabaga_gfx"):
        args.extend(["--cfg", 'feature="virgl_renderer"'])
    if crate == "rutabaga_gfx":
        # Same fence protocol as build.rs with virgl_renderer enabled.
        fence = args.index("fence_passing_option1")
        if args[fence-1] != "--cfg":
            sys.exit("unexpected rutabaga_gfx fence configuration")
        del args[fence-1:fence+1]
        args.extend(["--cfg", "gfxstream_unstable", "-l", "dylib=virglrenderer"])

    # Droid-VM calls the rand 0.9 spelling, but locks 0.8.5. Re-export the
    # locked RNG under both names, with its original RngCore.
    if crate in ("devices", "aarch64"):
        i = next(i for i, arg in enumerate(args) if arg.startswith("rand="))
        lib = Path(args[i][5:])
        shim = lib.with_name("libcompat_rand.rlib")
        if not shim.exists():
            search = [f for arg in args if arg.startswith("dependency=") for f in ("-L", arg)]
            subprocess.run([rustc, "--edition=2021", "--crate-name=compat_rand", "--crate-type=rlib",
                            "--target=aarch64-linux-android", "-Cpanic=abort", *search,
                            "--extern", "rand08=" + str(lib), "-", "-o", str(shim)],
                           input=b"pub use rand08::*; pub use rand08::thread_rng as rng;\n",
                           close_fds=False, check=True)
        args[i] = "rand=" + str(shim)
        args.append("-Ldependency=" + str(lib.parent))
os.execvp(rustc, [rustc, *args])
RUSTC
    chmod +x android-rustc
    export RUSTC_WRAPPER=/work/android-rustc GFXSTREAM_PATH=/work/libs
    export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER=/work/android-clang
    export CC_aarch64_linux_android=/work/android-clang AR_aarch64_linux_android=ar
    export CFLAGS_aarch64_linux_android='-I/work/dep/wayland/src -I/work/obj'
    export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS='-Lnative=/work/libs -Clink-arg=-Wl,-z,max-page-size=16384 -Clink-arg=-Wl,--no-undefined'
    export LIBCLANG_PATH=/usr/lib/llvm-16/lib MINIJAIL_BINDGEN_TARGET=aarch64-linux-android35
    export BINDGEN_EXTRA_CLANG_ARGS='--target=aarch64-linux-android35 --sysroot=/work/ndk/sysroot -I/work/ndk/sysroot/usr/include/aarch64-linux-android'
    export PKG_CONFIG_ALLOW_CROSS=1 PKG_CONFIG_LIBDIR=/work/libs
    export V4L2R_VIDEODEV2_H_PATH=/work/v4l2
    mkdir v4l2
    ln -s /work/ndk/sysroot/usr/include/linux/videodev2.h v4l2/
    export CARGO_PROFILE_RELEASE_DEBUG=0 CARGO_INCREMENTAL=0 CARGO_PROFILE_RELEASE_OPT_LEVEL=2
    cd crosvm
    local features=gunyah,balloon,config-file,android-sparse,net,qcow,usb,audio,audio_aaudio,fs_runtime_ugid_map,geniezone,gdb,media,gpu,gfxstream,android_display,vnc
    echo "Building crosvm for aarch64-linux-android (GPU, Gunyah, VNC and Android display)"
    if ! cargo build --locked --target aarch64-linux-android --no-default-features \
        --release --bin crosvm --features "$features" >/work/cargo.log 2>&1; then
        tail -120 /work/cargo.log
        exit 1
    fi
    tail -2 /work/cargo.log
    sha256sum -c /work/cargo-inputs
    # Exercise the two real, patched modules with the host libc already built by Cargo.
    local libc module
    libc=$(find target/release -name 'liblibc-*.rlib' -print -quit)
    for module in ram_pool runtime_parcel_plan; do
        rustc --edition=2021 --test "hypervisor/src/gunyah/$module.rs" --extern "libc=$libc" -o /work/unit
        /work/unit
    done
    strip -o /work/out/crosvm target/aarch64-linux-android/release/crosvm
    cd /work/out
    python3 - <<'ELF'
from pathlib import Path
import re, subprocess

def elf(path, *options):
    return subprocess.check_output(["readelf", "-W", *options, path], text=True)

def check(value, what):
    if not value:
        raise SystemExit("ELF check failed: " + what)

def contract(path):
    info = elf(path, "-h", "-l", "-n", "-d", "--dyn-syms")
    needed = set(re.findall(r"\(NEEDED\).*\[(.*?)\]", info))
    runpath = re.findall(r"\(RUNPATH\).*\[(.*?)\]", info)
    imports = set(re.findall(r"\bUND\s+(virgl_\w+)\b", info))
    return info, needed, runpath, imports

info, needed, runpath, imports = contract("crosvm")
_, r2libs, r2path, r2imports = contract("../r2-vmm")
for field in [r"Class:\s+ELF64", r"Type:\s+DYN", r"Machine:\s+AArch64", r"interpreter: /system/bin/linker64\]",
              r"Android.*description data: 23 00 00 00"]:
    check(re.search(field, info), field)
check(not re.search(r"GLIBC_|\(TEXTREL\)|\(RPATH\)", info), "host dependencies or unsafe relocations")
loads = re.findall(r"^\s*LOAD\s+.*?\s(0x\w+)$", info, re.M)
check(loads and all(int(x, 16) >= 16384 for x in loads), "segment alignment")
check(needed == r2libs and len(needed) == 16, "DT_NEEDED " + str(needed ^ r2libs))
check(runpath == r2path and len(runpath) == 1, "RUNPATH")
check(imports == r2imports and len(imports) == 33, "R2 virgl imports " + str(imports ^ r2imports))
renderer = elf("../libs/libvirglrenderer.so", "--dyn-syms", "-d")
check(re.search(r"SONAME.*\[libvirglrenderer\.so\]", renderer), "renderer SONAME")
exports = set(re.findall(r"\bFUNC\s+GLOBAL\s+DEFAULT\s+\d+\s+(\w+)", renderer))
check(imports <= exports, "missing exports " + str(imports - exports))
shim, vmm = Path("shim.bin").read_bytes(), Path("crosvm").read_bytes()
check(shim[8:20] == b"DVMUVHSM\x04\0\0\0" and vmm.count(shim) == 1, "embedded ABI v4 shim")
check(b"DROIDVM_RAM_POOL_REQUIRED" in vmm and b"streamed window exceeds byte budget" in shim, "Gunyah path")
Path("readelf.txt").write_text(info)
print("PASS ELF64 Android API 35 AArch64 PIE, embedded ABI v4 shim, R2 RUNPATH and 33/33 virgl imports")
print("DT_NEEDED:", ", ".join(sorted(needed)))
ELF
    sha256sum crosvm shim.bin | tee SHA256SUMS
    tar -cf - crosvm shim.bin readelf.txt SHA256SUMS >&3
}


python3 -B -u - "$root" "$(declare -f build_inside)" "$@" <<'PY'
import argparse
from concurrent.futures import ThreadPoolExecutor
import gzip
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

root = Path(sys.argv[1])
docker_script = sys.argv[2] + "\nbuild_inside\n"
patches = root / "patches/tb710fu/crosvm"
env = os.environ
sdk = Path(env.get("ANDROID_SDK_ROOT") or env.get("ANDROID_HOME") or
           Path.home() / ("Library/Android/sdk" if sys.platform == "darwin" else "Android/Sdk"))
ndk = env.get("ANDROID_NDK_HOME") or env.get("ANDROID_NDK_ROOT") or sdk / "ndk/27.1.12297006"
assets = Path(env.get("GB_HOST_DIR") or Path.home() / "Workspace/personal/tb710fu-assets")
warning = ("Development only. Install matching crosvm, embedded shim and adapter BEFORE or WITH the "
           "new kernel. R2 crosvm refuses even 2 GiB with the 4096 MiB pool. "
           "See patches/tb710fu/terminal/memory-policy.md.")
parser = argparse.ArgumentParser(prog="scripts/build-crosvm-4g.sh", allow_abbrev=False, epilog=warning)
mode = parser.add_mutually_exclusive_group(required=True)
mode.add_argument("--verify-patches", action="store_true", help="verify the full upstream and 4 GiB patch round trip")
mode.add_argument("--build", action="store_true", help="also build the shim and Android VMM in Linux arm64 Docker")
parser.add_argument("--source-archive", type=Path, help="offline pinned GitHub codeload crosvm tar.gz")
parser.add_argument("--release-dir", type=Path, default=assets / "releases/alpha1-r2-device",
                    help="R2 folder containing system.img.gz and system_ext.img.gz")
parser.add_argument("--renderer", type=Path, help="link a new libvirglrenderer.so (default R2)")
parser.add_argument("--ndk", type=Path, default=ndk, help="host Android NDK r27b root")
parser.add_argument("--aidl", type=Path, default=sdk / "build-tools/35.0.0/aidl", help="host SDK aidl")
parser.add_argument("--out", type=Path, help="new or empty build directory (default artifacts/crosvm-4g)")
args = parser.parse_args(sys.argv[3:])
out = (args.out or Path("artifacts/crosvm-4g")).resolve()
if args.verify_patches and (args.renderer or args.out):
    parser.error("--renderer and --out require --build")
if args.build:
    print("WARNING:", warning, file=sys.stderr)
    if out.exists() and (not out.is_dir() or any(out.iterdir())):
        parser.error(f"choose a new or empty output directory: {out}")

def check(path, expected):
    h = hashlib.sha256()
    with path.open("rb") as src:
        for block in iter(lambda: src.read(1024 * 1024), b""):
            h.update(block)
    if h.hexdigest() != expected:
        sys.exit(f"SHA-256 mismatch for {path}: {h.hexdigest()}, expected {expected}")

def check_tree(tree, expected):
    h = hashlib.sha256()
    for path in sorted(tree.rglob("*"), key=lambda p: p.as_posix()):
        if not path.is_symlink() and path.is_file():
            h.update(path.relative_to(tree).as_posix().encode() + b"\0" + hashlib.sha256(path.read_bytes()).digest())
    if h.hexdigest() != expected:
        sys.exit(f"{tree}: unexpected source tree SHA-256 {h.hexdigest()}")

def fetch(url, path):
    path.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location", "--proto", "=https",
                    "--retry", "3", "--max-time", "120", "-o", path, url], check=True)

def apply(tree, name, reverse=False):
    command = ["git", "apply", "--whitespace=error"] + (["--reverse"] if reverse else [])
    patch = patches / (name + ".patch")
    subprocess.run([*command, "--check", patch], cwd=tree, check=True)
    subprocess.run([*command, patch], cwd=tree, check=True)

def stage(work):
    rev = "849e05f12d5c8d4c36af8e15763986d242cd43b5"
    archive = args.source_archive or work / "crosvm.tar.gz"
    if not args.source_archive:
        fetch(f"https://codeload.github.com/Droid-VM/crosvm/tar.gz/{rev}", archive)
    check(archive, "a5b2644a993ec04a2a11d2bd5ef28e94995ae22f28468bc2d9a4e0f562e5b4d9")
    tree = work / "crosvm"
    tree.mkdir()
    subprocess.run(["tar", "-xzf", archive, "--strip-components=1", "-C", tree], check=True)
    pristine = "7b81577351f6c31c4c72118f230bd2a63497439fd1920f815e89dc6b828e76cd"
    check_tree(tree, pristine)
    print("PASS Droid-VM/crosvm", rev)
    series = """
        sandbox-host-kernel-detection bounded-runtime-parcels-v2
        adaptive-runtime-parcels-v3 required-runtime-window-pin
        streamed-parcel-acceptance-v4 bounded-pmd-collapse
        coordinated-prepin-compaction inherited-prepin-pipe
        pin-faulted-native-ram dense-ram-pool terminal-pool-routing
        vm-owned-window-pin android17-pci-cam-reservation
        android17-console-queue-limits display-parameters-compat-null
        private-runtime-library-path private-library-namespace
    """.split()
    meta = json.loads((patches.parent / "terminal/terminal-4g-source.json").read_text())
    draft = "patches/tb710fu/crosvm/terminal-4g.patch"
    pins = meta["patches"][draft]
    check(root / draft, pins["sha256"])
    # The fourth file is absent from the retained R2 snapshots. Pin the real
    # upstream main.rs, its ABI-v4 preimage, and the patched result separately.
    main = "droidvm-shim/src/main.rs"
    check(tree / main, "f9f0ffdb35487348473ad9cc6a11ead1ff4563f2addec7afebbf1f04f20741fe")
    records = pins["files"]
    if len(records) != 4 or records[main]["retained_source"] is not None:
        sys.exit("review the changed terminal-4g source manifest")
    records[main].update(before_sha256="68bcbe96901065974a1259b78267530ccacb789986a9cf090756b762cd37932f",
                         after_sha256="402f0f64fa281d2f61132e947643ebeb8077102270e316aa1d6dab9e7b8ed98a")
    for fields in records.values():
        if fields["retained_source"]:
            check(root / fields["retained_source"], fields["before_sha256"])

    def state(which):
        for name, fields in records.items():
            check(tree / name, fields[which + "_sha256"])

    def forward():
        for name in series:
            apply(tree, name)
        state("before")
        apply(tree, "terminal-4g")
        state("after")
        check_tree(tree, "8a77aad1e48b13585263616a1c529ff434dd65ec4cbdbf5a447cb894f9ff73a1")

    forward()
    apply(tree, "terminal-4g", reverse=True)
    state("before")
    for name in reversed(series):
        apply(tree, name, reverse=True)
    # The v3 hunk starts at -0,0 but names a real preimage instead of /dev/null.
    # Git may leave that one empty file behind after a successful reverse.
    empty = tree / "hypervisor/src/gunyah/runtime_parcel_plan.rs"
    if empty.is_file() and empty.stat().st_size == 0:
        empty.unlink()
    check_tree(tree, pristine)
    print(f"PASS {len(series)} prerequisites + terminal-4g forward/reverse, all four files including {main}")
    if args.build:
        forward()


# Only regular files from AOSP. Gitiles archive timestamps vary, so hash
# decompressed paths and bytes before invoking any tools on the result.
aosp = """system/libbase bdf0f4db82fae78492c92a55d473aacc4e963e79 include base
system/core e9d1fa3705d7fbd0ac1c942bc4c276161bfbfed1 libcutils/include cutils
system/logging 58dac317ea08b8f275ebd01ce864acab2de30b93 liblog/include log
frameworks/native fcbde2bcff56ca1d7bec9cabf8bdca5e288bf103 libs/nativewindow/include nativewindow
frameworks/native fcbde2bcff56ca1d7bec9cabf8bdca5e288bf103 libs/binder/ndk/include_platform binder
frameworks/native fcbde2bcff56ca1d7bec9cabf8bdca5e288bf103 aidl/gui gui
external/wayland bdb389207f7113c752e8e6fee1c2897168ba473b . wayland
external/libffi 30e76ea6cdd84cbbaa5dd5e5bbfce29538328fb4 . ffi
external/fmtlib d50695f04854e474766da7d713bf8242f4ceb4f8 include fmt
frameworks/native fcbde2bcff56ca1d7bec9cabf8bdca5e288bf103 libs/nativebase/include nativebase
system/core e9d1fa3705d7fbd0ac1c942bc4c276161bfbfed1 libsystem/include system
external/minijail ab6cd0f786481e2deecfe6f8563ae0d2416bd460 . minijail"""
avf_files = """
    Android.bp crosvm_android_display_client.cpp crosvm_android_display_client.h
    media_codec_abi.h media_codec_dl.cpp media_codec_dl.h
    surface_control_abi.h surface_control_dl.cpp surface_control_dl.h
    aidl/android/crosvm/DisplayConfig.aidl aidl/android/crosvm/ICrosvmAndroidDisplayService.aidl
""".split()

def android_deps(work):
    avf = work / "avf"
    client = avf / "libs/android_display_backend"
    avf_rev = "862c6af544ce4ca89e5dc8f1aca10a832367d77f"
    raw = f"https://raw.githubusercontent.com/Droid-VM/Virtualization/{avf_rev}/libs/android_display_backend"
    vnc = work / "vnc.tar.gz"
    vnc_url = "https://codeload.github.com/Droid-VM/libvncserver/tar.gz/9fadbca38747c55a03c8e8a4b7ac640b69899964"

    def extract(spec):
        project, rev, part, name = spec.split()
        suffix = "" if part == "." else "/" + part
        archive = work / (name + ".tar.gz")
        fetch(f"https://android.googlesource.com/platform/{project}/+archive/{rev}{suffix}.tar.gz", archive)
        dest = work / name if name == "minijail" else work / "dep" / name
        with tarfile.open(archive, "r:gz") as tar:
            for member in tar:
                if not member.isfile():
                    continue
                path = Path(member.name)
                if path.is_absolute() or ".." in path.parts or member.size > 16 * 1024 * 1024:
                    sys.exit(f"unexpected Gitiles archive member {member.name}")
                (dest / path).parent.mkdir(parents=True, exist_ok=True)
                with (dest / path).open("xb") as f:
                    shutil.copyfileobj(tar.extractfile(member), f)

    with ThreadPoolExecutor(max_workers=6) as pool:
        jobs = [pool.submit(extract, line) for line in aosp.splitlines()]
        jobs.extend(pool.submit(fetch, raw + "/" + path, client / path) for path in avf_files)
        jobs.append(pool.submit(fetch, vnc_url, vnc))
        for job in jobs:
            job.result()
    check_tree(work / "dep", "d27bc16475fb8d0a40be52f66e374086c2f505120103c66c864b21d1775db5af")
    check_tree(work / "minijail", "4add1072b2fc6e9220e8c80a61ced6d69754cc9125026636b053d837997fd835")
    # jail/build.rs executes this script directly to compile the seccomp policies.
    (work / "minijail/tools/compile_seccomp_policy.py").chmod(0o755)
    check_tree(avf, "47cb0606127a6caaec7e6b8d4ac9074b09833f5ca10590ebf87f3bf3d9555f4e")
    check(vnc, "5b0ce30a74ffb531cdeeb0a9c2d50f57e950873de7b0b315a2d89f7e46daa3fb")
    (work / "dep/vnc").mkdir()
    subprocess.run(["tar", "-xzf", vnc, "--strip-components=1", "-C", work / "dep/vnc"], check=True)
    for name in ("avf-display-mediation-mica-v17", "owned-cpu-frame-resume-mica-v17"):
        apply(avf, name)
    for header in ("avf-display-mica-v17.h", "display-cpu-frame-store.h"):
        shutil.copyfile(patches / header, client / header)
    shutil.copytree(patches / "avf-display-mica-v17", client / "avf_mica_v17")
    check_tree(avf, "c75f2f3f3064e801fe80865af8a1c324394c262502e9b64c072ea3bf764554c6")
    print("PASS pinned AVF, mica v17 display patches, libvncserver and AOSP dependencies")
    return client

def display_client(work, client, tools):
    gen = work / "gen"
    gen.mkdir()
    interfaces = [client / "aidl", client / "avf_mica_v17/aidl"]
    subprocess.run([args.aidl.resolve(), "--lang=ndk", "--min_sdk_version=35", "--out=gen",
                    "--header_out=gen", "-Idep/gui", *["-I" + str(i) for i in interfaces],
                    *sorted(client.rglob("*.aidl"))], cwd=work, check=True)
    # Android platform libc++.so uses std::__1. NDK app libc++ uses std::__ndk1.
    (gen / "platform_abi.h").write_text("#include <__config_site>\n#undef _LIBCPP_ABI_NAMESPACE\n"
                                        "#define _LIBCPP_ABI_NAMESPACE __1\n")
    includes = "base cutils nativebase system binder nativewindow log fmt".split()
    objects = []
    for cpp in sorted(client.glob("*.cpp")) + sorted(gen.rglob("*.cpp")):
        obj = work / (cpp.name + ".o")
        subprocess.run([tools / "bin/aarch64-linux-android35-clang++", "-std=gnu++20", "-O2",
                        "-fPIC", "-DNDEBUG", "-DFMT_HEADER_ONLY", "-include", "gen/platform_abi.h",
                        "-Igen", *["-Idep/" + i for i in includes], "-c", cpp.relative_to(work),
                        "-o", obj], cwd=work, check=True)
        objects.append(obj)
    subprocess.run([tools / "bin/llvm-ar", "rcs", work / "libs/libcrosvm_android_display_client.a",
                    *objects], check=True)


release = {
    "system": ("ba3dc15ff6bae0d2633c4d6435a54a616b0fd48173fb72413d1c8cffd943cbec", 1112113152),
    "system_ext": ("9d93f4f75109d6373d9acc658868ba43bee348259fbf57ae04f92d151ff766a3", 391720960),
}

def send_inputs(stream, work, tools):
    with tarfile.open(fileobj=stream, mode="w|", bufsize=1024 * 1024) as tar:
        for name in ["crosvm", "minijail", "libs", "dep/ffi", "dep/wayland", "dep/vnc/include"]:
            tar.add(work / name, arcname=name)
        target = "sysroot/usr/lib/aarch64-linux-android"
        for path in [tools / "sysroot/usr/include", tools / target / "35",
                     *sorted((tools / target).glob("*.a")),
                     tools / "lib/clang/18/lib/linux/libclang_rt.builtins-aarch64-android.a",
                     tools / "lib/clang/18/lib/linux/aarch64/libunwind.a"]:
            tar.add(path, arcname="ndk/" + str(path.relative_to(tools)))
        # Only the EROFS filesystem, excluding image padding and AVB footer.
        for name, (_, size) in release.items():
            with gzip.open(args.release_dir / (name + ".img.gz")) as img:
                member = tarfile.TarInfo("images/" + name + ".img")
                member.size = size
                tar.addfile(member, img)

def build(work):
    tag = "darwin-x86_64" if sys.platform == "darwin" else "linux-x86_64"
    tools = args.ndk.resolve() / "toolchains/llvm/prebuilt" / tag
    for path in (tools / "bin/aarch64-linux-android35-clang++", tools / "lib/clang/18", args.aidl):
        if not path.exists():
            sys.exit(f"missing {path} (set --ndk and --aidl)")
    jobs = int(env.get("GB_CROSVM_JOBS", "4"))
    if jobs < 1:
        sys.exit("GB_CROSVM_JOBS must be positive")
    (work / "libs").mkdir()
    if args.renderer:
        shutil.copyfile(args.renderer, work / "libs/libvirglrenderer.so")
    subprocess.run(["docker", "info"], stdout=subprocess.DEVNULL, check=True)
    for name, (digest, _) in release.items():
        check(args.release_dir / (name + ".img.gz"), digest)
    display_client(work, android_deps(work), tools)
    image = "rust@sha256:ee8a3230f0354f37138a93947f3e75893448215e160623e125340aa2da114b1d"
    command = ["docker", "run", "--rm", "--init", "--platform", "linux/arm64", "-i", "-w", "/work",
               "--tmpfs", "/work/images:rw,size=3800m", "-e", f"CARGO_BUILD_JOBS={jobs}",
               image, "bash", "-euo", "pipefail", "-c", docker_script]
    print("Streaming private build inputs to Linux arm64 Docker")
    result = work / "result.tar"
    with result.open("wb") as dest, subprocess.Popen(command, stdin=subprocess.PIPE, stdout=dest) as proc:
        with proc.stdin:
            send_inputs(proc.stdin, work, tools)
        if proc.wait():
            sys.exit("Android crosvm build failed")
    with tarfile.open(result, "r:") as tar:
        names = ["crosvm", "shim.bin", "readelf.txt", "SHA256SUMS"]
        if tar.getnames() != names or any(not item.isfile() for item in tar):
            sys.exit("unexpected Docker output")
        out.mkdir(parents=True, exist_ok=True)
        for name in names:
            with (out / name).open("xb") as dst:
                shutil.copyfileobj(tar.extractfile(name), dst)
    (out / "crosvm").chmod(0o755)
    print(f"Development artifacts: {out}. {warning}")

with tempfile.TemporaryDirectory(prefix="gb-crosvm-") as tmp:
    work = Path(tmp).resolve()
    env["GIT_CEILING_DIRECTORIES"] = str(work)
    stage(work)
    if args.build:
        build(work)
PY
