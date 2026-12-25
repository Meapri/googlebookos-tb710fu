#!/usr/bin/env bash
# Host patch check, or an isolated arm64 developer build of the Alpha 1 R2 tree.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/build-kernel-4g.sh MODE [--kernel-source FILE] [--out DIR]

Choose one mode:
  --verify-patches  Check pinned R2 source, apply and reverse the 4 GiB patch.
                    Needs Python 3, tar and git. No Docker or device required.
  --compile-check   Compile the patched Gunyah objects in ARM64 Linux.
  --build-image     Build a raw ARM64 Image for development only. DO NOT FLASH.
                    Update crosvm, shim and adapter together first. Read
                    patches/tb710fu/terminal/memory-policy.md.

FILE defaults to $GB_HOST_DIR/releases/alpha1-r2-device/kernel-source.tar.gz
(GB_HOST_DIR defaults to $HOME/Workspace/personal/tb710fu-assets).
--out saves the verification report or build artifacts in a new or empty
directory. By default compile checks discard artifacts and Image builds use
./artifacts/kernel-4g. Use --out - to stream a build tar archive.
Set GB_KERNEL_JOBS to limit parallel make jobs.
USAGE
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# Used both in a small host temp directory and in the disposable Linux build.
# The release SHA256SUMS pins the whole tree, including the Makefiles we run.
stage_kernel() {
    # A caller's TMPDIR can be inside a checkout. Keep git apply in the staged tree.
    GIT_CEILING_DIRECTORIES="$(pwd -P)" python3 - "$@" <<'PY'
import hashlib
import json
from pathlib import Path
import subprocess
import sys

source, repo, mode = sys.argv[1:]
patch = "patches/tb710fu/kernel/gunyah-terminal-4g.patch"
manifest = Path(repo) / "patches/tb710fu/terminal/terminal-4g-source.json"
pins = json.loads(manifest.read_text())["patches"][patch]
tree = Path("kernel")

def check(path, expected):
    sha = hashlib.sha256()
    with open(path, "rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            sha.update(block)
    if sha.hexdigest() != expected:
        sys.exit(f"{path}: SHA-256 mismatch: expected {expected}, got {sha.hexdigest()}")
    return sha.hexdigest()

def check_tree(which):
    for path, hashes in pins["files"].items():
        check(tree / path, hashes[which + "_sha256"])
    print(f"Verified {len(pins['files'])} {which} hashes")

release = "d943b26a34867b148febafa1f17e7e798b7aef82022a9119fca4e50dc9222357"
print(check(source, release), " kernel-source.tar.gz")
print(check(Path(repo) / patch, pins["sha256"]), " " + patch)
# Extract only the four touched files on case-insensitive macOS volumes.
members = [str(tree / path) for path in pins["files"]] if mode == "--verify-patches" else []
subprocess.run(["tar", "-xzf", source, *members], check=True)
check_tree("before")
apply = ["git", "apply", "--whitespace=error"]
for flags, state in [([], "after"), (["--reverse"], "before")]:
    subprocess.run([*apply, *flags, "--check", str(Path(repo) / patch)], cwd=tree, check=True)
    subprocess.run([*apply, *flags, str(Path(repo) / patch)], cwd=tree, check=True)
    check_tree(state)
print(f"Forward and reverse patch checks passed ({len(pins['files'])} files).")
if mode != "--verify-patches":
    subprocess.run([*apply, str(Path(repo) / patch)], cwd=tree, check=True)
    check_tree("after")
PY
}

# This function runs in Linux. Only the artifact tar stream goes to stdout.
build_inside() {
    local mode=$1 source=$2 jobs=${3:-$(nproc)}
    exec 3>&1 >&2
    mkdir /work
    cd /work
    tar -xf - --no-same-owner
    stage_kernel "$source" /work "$mode" | tee /work/build-info.txt
    cd kernel
    export ARCH=arm64 LLVM=-16 LC_ALL=C TZ=UTC
    export KBUILD_BUILD_USER=googlebookos KBUILD_BUILD_HOST=tb710fu KBUILD_BUILD_VERSION=1
    export KBUILD_BUILD_TIMESTAMP='Thu Jan 1 00:00:00 UTC 1970' SOURCE_DATE_EPOCH=0
    {
        uname -m
        clang-16 --version
        ld.lld-16 --version
        pahole --version
    } | tee -a /work/build-info.txt

    make -s gki_defconfig
    # Use the public release certificate instead of generating a random key.
    scripts/config --set-str MODULE_SIG_KEY certs/stock-gki-module-cert.pem
    make -s olddefconfig
    grep -Fx 'CONFIG_GUNYAH=y' .config
    grep -Fx 'CONFIG_ARM64_4K_PAGES=y' .config
    make -s -j"$jobs" drivers/virt/gunyah/
    local objects=(drivers/virt/gunyah/gb-runtime-share.o drivers/virt/gunyah/gb-ram-pool.o)
    local file
    for file in "${objects[@]}"; do
        test -s "$file"
        readelf -h "$file" | grep 'Machine:.*AArch64'
    done
    nm "${objects[0]}" | grep ' U gb_gunyah_pool_info$'
    nm "${objects[1]}" | grep ' T gb_gunyah_pool_info$'

    {
        printf 'Developer build only. DO NOT FLASH. See patches/tb710fu/terminal/memory-policy.md\n'
        printf 'Kernel release: %s\n' "$(cat include/config/kernel.release)"
        dpkg-query -W bc binutils bison clang-16 flex git kmod libelf-dev libssl-dev lld-16 llvm-16 make openssl pahole python3
    } >> /work/build-info.txt
    mkdir /work/result
    cp .config "${objects[@]}" /work/build-info.txt /work/result/
    if [ "$mode" = --build-image ]; then
        printf 'Building the full ARM64 Image with %s jobs. This can take several minutes.\n' "$jobs"
        make -s -j"$jobs" Image
        grep ' T gb_gunyah_pool_info$' System.map
        # Check the ARM64 Image magic at offset 0x38 before exporting.
        if [ "$(od -An -tx1 -j56 -N4 arch/arm64/boot/Image | tr -d '[:space:]')" != 41524d64 ]; then
            echo 'Invalid ARM64 Image header' >&2
            exit 1
        fi
        cp arch/arm64/boot/Image /work/result/
    fi
    cd /work/result
    sha256sum -- .config * > SHA256SUMS
    cat SHA256SUMS
    tar --mtime=@0 --owner=0 --group=0 --numeric-owner -cf - -- .config * >&3
}

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
assets=${GB_HOST_DIR:-"$HOME/Workspace/personal/tb710fu-assets"}
source_file=$assets/releases/alpha1-r2-device/kernel-source.tar.gz
mode=''
out=''
while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help) usage; exit 0 ;;
        --verify-patches|--compile-check|--build-image)
            [ -z "$mode" ] || die "choose only one mode"
            mode=$1 ;;
        --kernel-source|--out)
            [[ $# -ge 2 && -n $2 && $2 != --* ]] || die "$1 needs a path"
            if [ "$1" = --out ]; then out=$2; else source_file=$2; fi
            shift ;;
        *) die "unknown argument: $1 (see --help)" ;;
    esac
    shift
done
[ -n "$mode" ] || { usage >&2; exit 2; }
[[ $source_file = /* ]] || source_file=$PWD/$source_file
[[ -f $source_file && -r $source_file ]] || die "cannot read $source_file"

if [ "$mode" = --build-image ]; then
    printf '%s\n' 'WARNING: DO NOT FLASH this development Image. Update crosvm, shim and adapter together first.' \
        'See patches/tb710fu/terminal/memory-policy.md for rollout and device checks.' >&2
    out=${out:-artifacts/kernel-4g}
fi
if [ -n "$out" ] && [ "$out" != - ]; then
    mkdir -p -- "$out"
    [ -z "$(ls -A -- "$out")" ] || die "output directory must be empty: $out"
fi

if [ "$mode" = --verify-patches ]; then
    tmp=$(mktemp -d)
    trap 'rm -rf -- "$tmp"' EXIT
    (cd "$tmp" && stage_kernel "$source_file" "$root" "$mode") | tee "$tmp/verification.txt"
    if [ -n "$out" ] && [ "$out" != - ]; then cp "$tmp/verification.txt" "$out/"; fi
    exit 0
fi

[[ -z ${GB_KERNEL_JOBS:-} || $GB_KERNEL_JOBS =~ ^[1-9][0-9]*$ ]] || die "GB_KERNEL_JOBS must be positive"
command -v docker >/dev/null || die "install Docker or Colima first"
docker info >/dev/null 2>&1 || die "Docker is not running (try colima start --cpu 6 --memory 6)"

# Cache the tools, never a previous kernel checkout or object file.
image=$(docker build -q --platform linux/arm64 - <<'DOCKERFILE'
FROM debian:bookworm@sha256:b67460dbc208490b4a9bc304fbf64bdbba683ac535343686e2fe5639eeffd9e6
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    bc binutils bison clang-16 dwarves flex git kmod libelf-dev libssl-dev lld-16 llvm-16 make openssl python3 \
    && rm -rf /var/lib/apt/lists/*
DOCKERFILE
)

save_artifacts() {
    case "$out" in
        '') tar -tf - >/dev/null ;;
        -) cat ;;
        *) tar -xkf - --no-same-owner -C "$out" ;;
    esac
}

# A single input stream works even when Colima cannot mount the source paths.
name=$(basename -- "$source_file")
COPYFILE_DISABLE=1 tar --no-xattrs -chf - \
    -C "$(dirname -- "$source_file")" "./$name" \
    -C "$root" patches/tb710fu/kernel/gunyah-terminal-4g.patch patches/tb710fu/terminal/terminal-4g-source.json |
    docker run --rm --init --interactive --network none --platform linux/arm64 "$image" \
        bash -euo pipefail -c "$(declare -f stage_kernel build_inside); build_inside \"\$@\"" \
        build-kernel "$mode" "$name" "${GB_KERNEL_JOBS:-}" |
    save_artifacts
printf '%s passed.\n' "$mode" >&2
