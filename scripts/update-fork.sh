#!/usr/bin/env bash
# Fork-owned host updates. Only the existing installer may contact the device.
set -euo pipefail
umask 077
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)

usage() {
    cat <<'USAGE'
Usage: scripts/update-fork.sh check DIR [--sha256 PIN]
       scripts/update-fork.sh check --tag TAG NEW_DIR [--sha256 PIN]
       scripts/update-fork.sh plan CURRENT_DIR TARGET_DIR [--current-sha256 PIN] [--sha256 PIN] [--allow-downgrade]
       scripts/update-fork.sh prepare CURRENT_DIR TARGET_DIR [--current-sha256 PIN] --sha256 PIN [--allow-downgrade] -- INSTALLER_OPTIONS
       scripts/update-fork.sh manifest DIR VERSION MIN_VERSION [--notes-url URL] [--rollback-to-sha256 PIN]

PIN is an independently trusted SHA-256 of fork-update.json. The original R2
baseline is pinned in the checker. prepare requires pins for both fork releases.
Use the installer's prepare options except --package. No flash, reset or wipe.
USAGE
}

fail() { printf 'error: %s\n' "$*" >&2; exit 2; }
verify() {
    cargo run --quiet --release --locked --manifest-path "$root/Cargo.toml" \
        -p gb-build --example update_fork -- "$@"
}

case ${1:-} in
    -h|--help) usage ;;
    check)
        shift
        if [[ ${1:-} == --tag ]]; then
            [[ $# == 3 || ( $# == 5 && $4 == --sha256 && $5 =~ ^[0-9a-f]{64}$ ) ]] || fail 'expected --tag TAG NEW_DIR [--sha256 PIN]'
            tag=$2
            dest=$3
            [[ $tag =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$ ]] || fail 'invalid release tag'
            shift 3
            command -v gh >/dev/null || fail 'gh is required to check a GitHub release'
            mkdir -- "$dest" || fail 'download requires a new private directory'
            gh release download "$tag" --repo github.com/Meapri/googlebookos-tb710fu --dir="$dest"
            verify check "$dest" --expected-tag "$tag" "$@"
        else
            verify check "$@"
        fi
        ;;
    manifest|plan) verify "$@" ;;
    prepare)
        [[ $# -ge 5 ]] || fail 'prepare requires CURRENT_DIR TARGET_DIR --sha256 PIN -- INSTALLER_OPTIONS'
        current=$2
        target=$3
        [[ $current == /* ]] || current=$PWD/$current
        [[ $target == /* ]] || target=$PWD/$target
        shift 3
        preflight=(prepare "$current" "$target")
        while [[ $# -gt 0 && $1 != -- ]]; do
            preflight+=("$1")
            shift
        done
        [[ ${1:-} == -- && $# -gt 1 ]] || fail 'pass installer options after --'
        shift
        # Never forward a second --package, arbitrary subcommands or --execute.
        installer=()
        while [[ $# -gt 0 ]]; do
            case $1 in
                --work|--serial|--edl-client|--loader|--python|--libusb|--root-key|--system-key|--avbtool|--openssl) ;;
                *) fail "unsupported prepare option: $1" ;;
            esac
            [[ $# -ge 2 && -n $2 && $2 != -* ]] || fail "missing value for $1"
            if [[ $1 == --work ]]; then preflight+=(--work "$2"); fi
            installer+=("$1" "$2")
            shift 2
        done
        verify "${preflight[@]}"
        exec "$root/scripts/install/install.sh" prepare --package "$target" "${installer[@]}"
        ;;
    *) usage >&2; exit 2 ;;
esac
