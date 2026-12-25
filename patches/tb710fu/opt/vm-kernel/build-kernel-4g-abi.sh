#!/usr/bin/env bash
# Reproducible, 100% Stock-059/R2 vendor-module ABI-compatible builder for
# TB710FU 4 GiB Terminal + teardown-drain ARM64 kernel Image.
#
# Key differences vs scripts/build-kernel-4g.sh (developer-only Clang 16):
#   1. Requires exact AOSP prebuilt clang-r487747c (Clang 17.0.2 / LLD 17.0.2,
#      LLVM d9f89f4d16663d5012e5c09495f3b30ece3d2362) matching all 649 stock .ko
#      modules (prevents enforcing KCFI type-ID panics).
#   2. Preserves exact UTS_RELEASE / vermagic:
#        6.1.128-android14-11-g5c2cea985a84-ab13606743
#      via kernel/.scmversion + BUILD_NUMBER=13606743 (so /system_dlkm/lib/modules/$(uname -r)
#      loads all 60 signed GKI modules including zram.ko & bluetooth.ko).
#   3. Enables CONFIG_UDMABUF=y (required by R2 virglrenderer/gfxstream),
#      CONFIG_MODULE_SIG_KEY="certs/stock-gki-module-cert.pem", and
#      CONFIG_TRIM_UNUSED_KSYMS=y with synthesized abi_symbollist.raw
#      (exact 8,068 vmlinux KMI exports).
#   4. Applies gunyah-terminal-4g.patch + (by default) draft-gunyah-teardown-drain.patch
#      with forward+reverse hash checks.
#   5. Runs verify_kernel_abi.py on the built Image before exporting.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: patches/tb710fu/opt/vm-kernel/build-kernel-4g-abi.sh \
         --clang-dir DIR --out DIR \
         [--kernel-source FILE] [--no-teardown-drain] [--jobs N]

Options:
  --clang-dir DIR        Path to AOSP prebuilt clang-r487747c directory
                         (must contain bin/clang and bin/ld.lld; Linux x86_64 host
                         or Linux amd64 Docker container).
  --out DIR              New or empty output directory for Image, .config,
                         System.map, abi-report.txt, SHA256SUMS.
  --kernel-source FILE   Pinned R2 kernel-source.tar.gz
                         (default: $GB_HOST_DIR/releases/alpha1-r2-device/kernel-source.tar.gz).
  --no-teardown-drain    Apply only gunyah-terminal-4g.patch (skip draft-gunyah-teardown-drain.patch).
  --jobs N               Parallel make jobs (default: nproc).
USAGE
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

script_dir=$(cd -- "$(dirname -- "$0")" && pwd -P)
root=$(cd -- "$script_dir/../../../.." && pwd -P)
assets=${GB_HOST_DIR:-"$HOME/Workspace/personal/tb710fu-assets"}
source_file="$assets/releases/alpha1-r2-device/kernel-source.tar.gz"
clang_dir=""
out_dir=""
with_drain=1
jobs=""

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --clang-dir) clang_dir=${2:-}; shift ;;
        --out) out_dir=${2:-}; shift ;;
        --kernel-source) source_file=${2:-}; shift ;;
        --no-teardown-drain) with_drain=0 ;;
        --jobs) jobs=${2:-}; shift ;;
        *) die "unknown argument: $1" ;;
    esac
    shift
done

[ -n "$clang_dir" ] || { usage >&2; die "--clang-dir is required"; }
[ -n "$out_dir" ] || { usage >&2; die "--out is required"; }
[ -f "$source_file" ] || die "cannot read kernel source: $source_file"
[ -x "$clang_dir/bin/clang" ] || die "missing executable: $clang_dir/bin/clang"
[ -x "$clang_dir/bin/ld.lld" ] || die "missing executable: $clang_dir/bin/ld.lld"

if [ "$(uname -s)" != "Linux" ]; then
    die "run this script inside Linux x86_64 (or Docker --platform linux/amd64 with pahole >= 1.25)"
fi

mkdir -p "$out_dir"
[ -z "$(ls -A "$out_dir")" ] || die "output directory must be empty: $out_dir"
out_dir=$(cd -- "$out_dir" && pwd -P)
clang_dir=$(cd -- "$clang_dir" && pwd -P)
jobs=${jobs:-$(nproc)}

# 1. Verify exact AOSP Clang 17.0.2 r487747c toolchain identity
cc_ver=$("$clang_dir/bin/clang" --version | head -n 1)
lld_ver=$("$clang_dir/bin/ld.lld" --version | head -n 1)
case "$cc_ver" in
    *"based on r487747c) clang version 17.0.2"*"d9f89f4d16663d5012e5c09495f3b30ece3d2362"*) ;;
    *) die "unexpected Clang version (KCFI ABI requires AOSP r487747c 17.0.2): $cc_ver" ;;
esac
case "$lld_ver" in
    *"LLD 17.0.2"*) ;;
    *) die "unexpected LLD version (expected LLD 17.0.2): $lld_ver" ;;
esac

if command -v pahole >/dev/null 2>&1; then
    pahole_ver=$(pahole --version)
    if [ "$pahole_ver" = "v1.24" ]; then
        printf 'WARNING: pahole v1.24 (Debian Bookworm) triggers DW_TAG_label BTF warnings; prefer v1.25+ or AOSP v1.23.\n' >&2
    fi
else
    die "pahole is required for CONFIG_DEBUG_INFO_BTF=y"
fi

# 2. Verify pinned kernel-source.tar.gz SHA-256 and stage into clean temp dir
work=$(mktemp -d -t tb710fu-kbuild-XXXXXX)
trap 'rm -rf -- "$work"' EXIT

expected_src_sha="d943b26a34867b148febafa1f17e7e798b7aef82022a9119fca4e50dc9222357"
actual_src_sha=$(sha256sum "$source_file" | awk '{print $1}')
[ "$actual_src_sha" = "$expected_src_sha" ] || die "kernel-source.tar.gz SHA-256 mismatch: $actual_src_sha"

tar -xzf "$source_file" -C "$work"
cd "$work/kernel"

# 3. Apply 4 GiB patch (+ optional teardown-drain patch) with clean check
p4g="$root/patches/tb710fu/kernel/gunyah-terminal-4g.patch"
pdrain="$root/patches/tb710fu/kernel/draft-gunyah-teardown-drain.patch"
GIT_CEILING_DIRECTORIES="$work" git apply --whitespace=error --check "$p4g"
GIT_CEILING_DIRECTORIES="$work" git apply --whitespace=error "$p4g"
if [ "$with_drain" -eq 1 ]; then
    GIT_CEILING_DIRECTORIES="$work" git apply --whitespace=error --check "$pdrain"
    GIT_CEILING_DIRECTORIES="$work" git apply --whitespace=error "$pdrain"
fi

# 4. Pin exact UTS_RELEASE / vermagic identity matching Stock 059 & R2
#    6.1.128-android14-11-g5c2cea985a84-ab13606743
printf '%s\n' '-android14-11-g5c2cea985a84' > .scmversion
export BUILD_NUMBER=13606743

# 5. Synthesize abi_symbollist.raw from all 34 android/abi_gki_aarch64* files
#    (exact 8,392 union -> exact 8,068 vmlinux KMI exports + 324 system_dlkm exports)
python3 - <<'PY'
from pathlib import Path
syms = set()
for p in sorted(Path("android").glob("abi_gki_aarch64*")):
    if p.name.endswith((".stg", ".allowed_breaks")):
        continue
    for line in p.read_text(encoding="utf-8").splitlines():
        s = line.strip()
        if s and not s.startswith(("#", "[")):
            syms.add(s)
assert len(syms) == 8392, f"unexpected KMI symbol union count: {len(syms)}"
Path("abi_symbollist.raw").write_text("\n".join(sorted(syms)) + "\n", encoding="utf-8")
PY

# 6. Configure kernel identically to R2 IKCFG_ST
export PATH="$clang_dir/bin:$PATH"
export ARCH=arm64 LLVM=1 LLVM_IAS=1 LC_ALL=C TZ=UTC
export KCFLAGS="-D__ANDROID_COMMON_KERNEL__"
export KBUILD_BUILD_USER=build-user
export KBUILD_BUILD_HOST=build-host
export KBUILD_BUILD_VERSION=1
export KBUILD_BUILD_TIMESTAMP='Thu Jan 1 00:00:00 UTC 1970'
export SOURCE_DATE_EPOCH=0

make -s gki_defconfig
scripts/kconfig/merge_config.sh -m .config "$script_dir/tb710fu-r2-abi.fragment"
make -s olddefconfig

# 7. Build uncompressed ARM64 Image
make -j"$jobs" Image

# 8. Mandatory ABI verification gate BEFORE exporting artifacts
gate_args=(--image arch/arm64/boot/Image --baseline "$script_dir/r2-abi-baseline.json" --require-4g)
if [ "$with_drain" -eq 1 ]; then
    gate_args+=(--require-teardown-drain)
fi
python3 "$script_dir/verify_kernel_abi.py" "${gate_args[@]}" | tee "$out_dir/abi-report.txt"

cp arch/arm64/boot/Image .config System.map "$out_dir/"
(cd "$out_dir" && sha256sum -- Image .config System.map abi-report.txt > SHA256SUMS)
printf 'ABI-verified kernel Image exported to %s\n' "$out_dir"
