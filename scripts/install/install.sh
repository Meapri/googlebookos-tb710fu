#!/bin/sh
# Linux and macOS launcher. Rust owns preparation, validation and flashing.
set -eu
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH= cd -- "$script_dir/../.." && pwd)

# Idle sleep drops USB in the middle of a write. caffeinate watches this process
# ID, which exec keeps, and exits with the installer. Closing the lid still sleeps.
keep_mac_awake() {
    [ "$(uname -s)" = Darwin ] && [ "${1-}" = flash ] || return 0
    command -v caffeinate >/dev/null 2>&1 || return 0
    for arg in "$@"; do
        if [ "$arg" = --execute ]; then
            caffeinate -i -w "$$" </dev/null >/dev/null 2>&1 &
            return 0
        fi
    done
}

bundled=$script_dir/gb-install
if [ -f "$bundled" ]; then
    if [ -x "$bundled" ]; then
        keep_mac_awake "$@"
        exec "$bundled" "$@"
    fi
    echo "Ignoring $bundled: it is not executable. To use it: chmod +x \"$bundled\"" >&2
fi

# rustup may be installed without being on PATH. Append its directory so that no
# other tool, such as python3 or openssl, is resolved differently.
for bin_dir in "${CARGO_HOME:-${HOME:-}/.cargo}/bin" "${HOMEBREW_PREFIX:-/opt/homebrew}/opt/rustup/bin"; do
    if ! command -v cargo >/dev/null 2>&1 && [ -x "$bin_dir/cargo" ]; then
        PATH=$PATH:$bin_dir
        export PATH
    fi
done
if command -v cargo >/dev/null 2>&1; then
    keep_mac_awake "$@"
    exec cargo run --release --locked --manifest-path "$root/Cargo.toml" -p gb-installer -- "$@"
fi

# Without cargo, accept an earlier release build only if no source is newer.
built=${CARGO_TARGET_DIR:-$root/target}/release/gb-install
if [ -f "$built" ] && [ -x "$built" ]; then
    newer=$(find "$root/Cargo.toml" "$root/Cargo.lock" "$root/crates" "$script_dir/edl_bridge.py" -type f -newer "$built")
    if [ -z "$newer" ]; then
        keep_mac_awake "$@"
        exec "$built" "$@"
    fi
    echo "Refusing $built: it is older than the installer source." >&2
fi
echo 'cargo not found. Install Rust stable 1.88 or newer from https://rustup.rs and open a' >&2
echo 'new terminal, or place the matching gb-install binary beside this script.' >&2
exit 1
