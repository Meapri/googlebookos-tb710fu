#!/usr/bin/env bash
# Use the Android.bp source set and checked-in generators' outputs, not host Meson defaults.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
export LC_ALL=C GIT_NO_REPLACE_OBJECTS=1
python3 -B -u - "$root" "$@" <<'PY'
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

root = Path(sys.argv[1])
sys.path.insert(0, str(root / "tests/virglrenderer_drafts"))
import run_tests as patches  # Same manifest validation and D93 order as the host tests.

env = os.environ
sdk = env.get("ANDROID_SDK_ROOT") or env.get("ANDROID_HOME") or (
    Path.home() / ("Library/Android/sdk" if sys.platform == "darwin" else "Android/Sdk"))
ndk = env.get("ANDROID_NDK_HOME") or env.get("ANDROID_NDK_ROOT") or Path(sdk) / "ndk/27.1.12297006"
repo = env.get("VIRGL_REPO") or Path.home() / "Workspace/external/Droid-VM/virglrenderer"
parser = argparse.ArgumentParser(prog="scripts/build-virglrenderer-android.sh", allow_abbrev=False,
    description="Build a development renderer. Does not install or contact a device.")
mode = parser.add_mutually_exclusive_group(required=True)
mode.add_argument("--verify-patches", action="store_true", help="offline full forward/reverse check")
mode.add_argument("--build", action="store_true", help="verify, reapply, link and inspect arm64-v8a API 35")
parser.add_argument("--virgl-repo", type=Path, default=repo, help="local Droid-VM/virglrenderer Git repo")
parser.add_argument("--ndk", type=Path, default=ndk, help="Android NDK root (tested with r27b)")
parser.add_argument("--deps", type=Path, help="offline directory containing libepoxy.tar.gz and xf86drm.h")
parser.add_argument("--crosvm", type=Path, help="also check the runtime crosvm ELF's virgl imports")
parser.add_argument("--out", type=Path, help="new or empty directory (default artifacts/virglrenderer-android)")
args = parser.parse_args(sys.argv[2:])
if args.verify_patches and (args.out or args.crosvm or args.deps):
    parser.error("--out, --crosvm and --deps require --build")
repo = args.virgl_repo.resolve()
out = (args.out or Path("artifacts/virglrenderer-android")).resolve()
if not repo.is_dir():
    parser.error(f"missing {repo} (ghid clone Droid-VM/virglrenderer or set --virgl-repo)")
if args.build and (repo in (out, *out.parents) or
                   (out.exists() and (not out.is_dir() or any(out.iterdir())))):
    parser.error(f"choose a new or empty output outside the source repository: {out}")

def stage(work):
    bridge = "android-image-bridge"
    metadata = patches.manifest(patches.VIRGL, bridge)
    tree = patches.materialize_d93(work, repo)
    for name, digest in metadata["source_requirements"].items():
        patches.check_hash(tree / name, digest)
    stack = (*patches.PLATFORM, bridge, *patches.D93, *patches.DRAFTS)
    for name in patches.DRAFTS:
        patches.apply(tree, patches.VIRGL, name)
    for name in reversed(stack):
        patches.apply(tree, patches.VIRGL, name, reverse=True)
    for entry in metadata["payloads"]:
        patches.check_hash(tree / entry["path"], entry["sha256"])
    if len(stack) != 16 or len(metadata["payloads"]) != 2 or len(patches.DRAFTS) != 4:
        sys.exit("review the changed D93 + drafts series before building")
    print(f"PASS {len(stack)} patches forward/reverse, including drafts 1-4 and both bridge headers")
    if args.build:
        for name in stack:
            patches.apply(tree, patches.VIRGL, name)
    return tree

# AOSP android-15.0.0_r1. Gitiles tar timestamps vary, so pin the input files,
# sorted by path. Never unpack links, special files or unrelated archive members.
EPOXY = "5b950d294475bba2fbb6e8d32f51f125485623f5"
DRM = "36c0832eab0a1c13a5ff1d5a11bf55d7ffec1374"
dispatch = ["src/dispatch_common.c", "src/dispatch_egl.c",
            "prebuilt-intermediates/src/egl_generated_dispatch.c",
            "prebuilt-intermediates/src/gl_generated_dispatch.c"]

def dependencies(work):
    include = work / "include"
    include.mkdir()
    archive = (args.deps or work) / "libepoxy.tar.gz"
    drm = include / "xf86drm.h"
    if args.deps:
        shutil.copyfile(args.deps / drm.name, drm)
    else:
        curl = ["curl", "--fail", "--silent", "--show-error", "--location", "--proto", "=https",
                "--retry", "3", "--max-time", "120"]
        base = "https://android.googlesource.com/platform/external"
        subprocess.run([*curl, "-o", archive, f"{base}/libepoxy/+archive/{EPOXY}.tar.gz"], check=True)
        url = f"{base}/libdrm/+/{DRM}/xf86drm.h?format=TEXT"
        drm.write_bytes(base64.b64decode(subprocess.check_output([*curl, url])))
    patches.check_hash(drm, "0a77be0703d3582068bc8562142d5396f12811e3217e1c698f3d5992660ad32a")
    files = [*dispatch, "src/dispatch_common.h", "prebuilt-intermediates/config.h",
             "include/epoxy/common.h", "include/epoxy/egl.h", "include/epoxy/gl.h",
             "prebuilt-intermediates/include/epoxy/egl_generated.h",
             "prebuilt-intermediates/include/epoxy/gl_generated.h"]
    digest = hashlib.sha256()
    with tarfile.open(archive, "r:gz") as tar:
        for path in sorted(files):
            member = tar.getmember(path)
            if not member.isfile() or member.size > 16 * 1024 * 1024:
                sys.exit(f"invalid libepoxy member: {path}")
            data = tar.extractfile(member).read()
            digest.update(hashlib.sha256(data).digest())
            target = work / "epoxy" / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
    if digest.hexdigest() != "b4cb2d5f414a99847dc9a78b7c3ad182ec97a6cded940dc282fe409ed25d7b4b":
        sys.exit("libepoxy input hash mismatch")

    # os_misc.c uses two platform-only interfaces. Forward them to the actual
    # NDK liblog and Bionic functions, without a private libcutils dependency.
    (include / "log").mkdir()
    (include / "log/log.h").write_text("""#include <android/log.h>
#define LOG_PRI(priority, tag, ...) __android_log_print(priority, tag, __VA_ARGS__)
""")
    (include / "cutils").mkdir()
    (include / "cutils/properties.h").write_text("""#include <sys/system_properties.h>
#include <string.h>
#define PROPERTY_VALUE_MAX PROP_VALUE_MAX
#define PROPERTY_KEY_MAX PROP_NAME_MAX
static inline int property_get(const char *key, char *value, const char *fallback) {
    int len = __system_property_get(key, value);
    if (len <= 0 && fallback) {
        strlcpy(value, fallback, PROP_VALUE_MAX);
        len = strlen(value);
    }
    return len;
}
""")

def build(work, tree):
    tag = "darwin-x86_64" if sys.platform == "darwin" else "linux-x86_64"
    tools = args.ndk.resolve() / "toolchains/llvm/prebuilt" / tag
    cc = tools / "bin/aarch64-linux-android35-clang"
    readelf = tools / "bin/llvm-readelf"
    if not cc.is_file() or not readelf.is_file():
        sys.exit(f"missing Android NDK API 35 tools in {tools} (set --ndk)")
    jobs = int(env.get("GB_VIRGL_JOBS", min(8, os.cpu_count() or 1)))
    if jobs < 1:
        sys.exit("GB_VIRGL_JOBS must be positive")
    dependencies(work)
    bp = (tree / "Android.bp").read_text().split("cc_library {", 1)[1]

    def entries(field):
        block = re.search(r"\b" + field + r":\s*\[(.*?)\]", bp, re.S)[1]
        return re.findall(r'"([^"]+)"', re.sub(r"//.*", "", block))

    sources = entries("srcs")
    if len(set(sources)) != 72 or len(sources) != 72 or not all(p.endswith(".c") for p in sources):
        sys.exit("unexpected Android.bp source list")
    common = ["-std=gnu17", "-O2", "-DNDEBUG", "-fPIC", "-fstack-protector-strong",
              "-D_FORTIFY_SOURCE=2", "-Iepoxy/include", "-Iepoxy/prebuilt-intermediates/include"]
    renderer = ["-DHAVE_CONFIG_H", "-include", "d93/prebuilt-intermediates/config.h",
                "-D__USE_GNU", "-DHAVE_MEMFD_CREATE=1",
                *["-Id93/" + item for item in entries("local_include_dirs")],
                "-Iinclude", "-isystem", tools / "sysroot/usr/include/drm"]
    epoxy = ["-Iepoxy/prebuilt-intermediates", "-Iepoxy/src"]
    changed = {f["path"] for name in patches.DRAFTS for f in patches.manifest(patches.VIRGL, name)["files"]
               if f["path"].endswith(".c")}
    if not changed.issubset(sources):
        sys.exit(f"draft sources missing from Android.bp: {changed.difference(sources)}")

    def compile_one(path):
        flags = renderer if path.startswith("d93/") else epoxy
        if path.removeprefix("d93/") in changed:
            flags = [*flags, "-Werror"]
        obj = path.replace("/", "_") + ".o"
        subprocess.run([cc, *common, *flags, "-c", path, "-o", obj], cwd=work, check=True)
        return obj

    units = ["d93/" + path for path in sources] + ["epoxy/" + path for path in dispatch]
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        objects = list(pool.map(compile_one, units))
    so = work / "libvirglrenderer.so"
    subprocess.run([cc, "-shared", "-Wl,--no-undefined,-z,defs,-z,relro,-z,now,-z,max-page-size=16384",
                    "-Wl,--build-id=sha1,-soname,libvirglrenderer.so,-s", "-o", so,
                    *objects, "-lm", "-ldl", "-llog"], cwd=work, check=True)
    print(f"PASS linked {len(sources)} renderer ({len(changed)} draft C files with -Werror) "
          f"+ {len(dispatch)} static libepoxy objects")
    inspect(tree, so, readelf)

def inspect(tree, so, readelf):
    def elf(path, *options):
        return subprocess.check_output([readelf, "--wide", *options, path], text=True)

    info = elf(so, "-h", "-l", "-d", "-n")
    dyn = elf(so, "--dyn-syms")
    for field in (r"Class:\s+ELF64", r"Type:\s+DYN", r"Machine:\s+AArch64",
                  r"SONAME.*\[libvirglrenderer\.so\]", r"\.note\.android\.ident",
                  r"Android[^\n]*\s+description data: 23 00 00 00"):
        if not re.search(field, info):
            sys.exit(f"missing ELF field: {field}")
    loads = re.findall(r"^\s*LOAD\s+.*?\s(0x\w+)$", info, re.M)
    if not loads or any(int(x, 16) < 16384 for x in loads):
        sys.exit("expected PT_LOAD alignment of at least 16 KiB")
    needed = set(re.findall(r"\(NEEDED\).*?\[(.*?)\]", info))
    if needed != {"libc.so", "libdl.so", "liblog.so", "libm.so"} or re.search(r"\((TEXTREL|RPATH|RUNPATH)\)", info):
        sys.exit(f"unexpected dynamic section:\n{info}")
    exports = set(re.findall(r"\bFUNC\s+GLOBAL\s+DEFAULT\s+\d+\s+(\w+)", dyn))
    header = (tree / "src/virglrenderer.h").read_text()
    public = set(re.findall(r"^VIRGL_EXPORT\s+[^;(]+?\b(virgl_\w+)\s*\(", header, re.M))
    required = public | {"virgl_egl_android_bridge_refresh", "virgl_egl_recovery_complete"}
    if len(public) != 47 or not required <= exports:
        sys.exit(f"unexpected virgl API ({len(public)} declarations), missing {required - exports}")
    blob = so.read_bytes()
    for marker in (b"GB_ANDROID_IMAGE_LINEAR_PROOF_V1", b"refresh_deferred",
                   b"GB-ANDROID-IMAGE-REFUSED:", b"GB-ANDROID-IMAGE-RECOVERY: context_recreated"):
        if marker not in blob:
            sys.exit(f"missing Android draft code: {marker!r}")
    if args.crosvm:
        vmm = elf(args.crosvm, "-h", "-l", "-d", "--dyn-syms")
        imports = set(re.findall(r"\bUND\s+(virgl_\w+)\b", vmm))
        if (not re.search(r"Machine:\s+AArch64", vmm) or "/system/bin/linker64" not in vmm or
                not re.search(r"\(NEEDED\).*\[libvirglrenderer\.so\]", vmm) or
                len(imports) != 33 or not imports <= exports):
            sys.exit(f"invalid runtime crosvm ({len(imports)} virgl imports), missing {imports - exports}")
        print(f"PASS all {len(imports)} runtime crosvm virgl imports found")
    digest = hashlib.sha256(blob).hexdigest()
    print(f"PASS ELF64 AArch64 Android API 35, SONAME {so.name}, {len(public)} public functions")
    print("DT_NEEDED:", ", ".join(sorted(needed)))
    print(f"{digest}  {so.name} ({so.stat().st_size} bytes)")
    out.mkdir(parents=True, exist_ok=True)
    for name, data in [(so.name, blob), ("readelf.txt", (info + dyn).encode()),
                       ("SHA256SUMS", f"{digest}  {so.name}\n".encode())]:
        with (out / name).open("xb") as dest:
            dest.write(data)
    print(f"Development artifacts: {out}. Rebuild both pinned inventories before packaging.")

with tempfile.TemporaryDirectory(prefix="gb-virgl-") as tmp:
    work = Path(tmp).resolve()
    source = stage(work)
    if args.build:
        build(work, source)
PY
