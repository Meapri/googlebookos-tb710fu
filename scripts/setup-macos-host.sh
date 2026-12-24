#!/usr/bin/env bash
# Check, or set up, an Apple Silicon Mac for developing this port and for
# preparing EDL installs. Never talks to a tablet. Works with macOS bash 3.2.
set -euo pipefail

usage() {
    cat <<'USAGE'
Usage: scripts/setup-macos-host.sh [--check | --setup] [--dir DIR]

  --check    Report what is ready or missing and change nothing (default).
             Exits 1 if anything required is missing.
  --setup    Install what is missing, then check again. Installs Homebrew
             packages, clones the pinned EDL client, creates its Python
             environment and downloads the public AVB test keys. Rust, Homebrew
             and existing files that differ are left for you to handle.
  --dir DIR  Location of edl-host, edl-python and keys
             (default: $GB_HOST_DIR, or the directory containing this checkout)
USAGE
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

root=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
mode=check
setup_command="./scripts/setup-macos-host.sh --setup"
host_dir=${GB_HOST_DIR:-$(dirname -- "$root")}
while [ $# -gt 0 ]; do
    case "$1" in
        --check) mode=check ;;
        --setup) mode=setup ;;
        --dir)
            [ $# -ge 2 ] || die "--dir needs a directory"
            host_dir=$2
            setup_command="$setup_command --dir $(printf '%q' "$2")"
            shift
            ;;
        -h | --help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
[ "$(uname -s)" = Darwin ] || die "this script is for macOS; see releases/alpha1/INSTALL.md for other hosts"
case "$host_dir" in /*) ;; *) host_dir=$PWD/$host_dir ;; esac

# Read pins from the source, so that they cannot drift from the installer.
min_rust=$(sed -n 's/^rust-version = "\(.*\)"$/\1/p' "$root/Cargo.toml")
edl_commit=$(sed -n 's/^pub const CLIENT_COMMIT: &str = "\([0-9a-f]*\)";$/\1/p' "$root/crates/gb-installer/src/edl.rs")
[ -n "$min_rust" ] || die "no rust-version in Cargo.toml"
[ "${#edl_commit}" -eq 40 ] || die "no CLIENT_COMMIT in crates/gb-installer/src/edl.rs"

edl_url=https://github.com/bkerler/edl.git
edl_host=$host_dir/edl-host
edl_venv=$host_dir/edl-python
edl_python=$edl_venv/bin/python
keys=$host_dir/keys
# Public AOSP development keys at the tag named in INSTALL.md.
key_url=https://android.googlesource.com/platform/external/avb/+/refs/tags/android-16.0.0_r1/test/data
key_names="testkey_rsa4096.pem testkey_rsa2048.pem"

key_sha256() {
    case "$1" in
        testkey_rsa4096.pem) echo 6a224754880a57ab9cbd308267cd157d94cf05a1c8cb851aec4090e045d24121 ;;
        testkey_rsa2048.pem) echo f1d5765a2bdfb92fb08aee021107c7ac1a7a3f590dafd853771c85375ef0fbd7 ;;
    esac
}

has() { command -v "$1" >/dev/null 2>&1; }
quote() { printf '%q' "$1"; }
sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }

# Without the Command Line Tools, /usr/bin/python3 and git open an install dialog.
has_clt() { xcode-select -p >/dev/null 2>&1; }

python_is_supported() {
    "$1" -c 'import sys; sys.exit(sys.version_info < (3, 10))' >/dev/null 2>&1
}

find_python() {
    local candidate
    has_clt || return 1
    for candidate in python3 python3.14 python3.13 python3.12 python3.11 python3.10 "$edl_python"; do
        if has "$candidate" && python_is_supported "$candidate"; then
            command -v "$candidate"
            return 0
        fi
    done
    return 1
}

find_adb() {
    local candidate
    for candidate in adb "${ANDROID_HOME:-$HOME/Library/Android/sdk}/platform-tools/adb"; do
        if has "$candidate"; then command -v "$candidate"; return 0; fi
    done
    return 1
}

libusb_path() {
    local prefix
    for prefix in "${HOMEBREW_PREFIX:-/opt/homebrew}" /usr/local; do
        if [ -f "$prefix/lib/libusb-1.0.dylib" ]; then
            printf '%s\n' "$prefix/lib/libusb-1.0.dylib"
            return 0
        fi
    done
    return 1
}

# Import what edl_bridge.py imports, isolated like the installer runs it, and
# load libusb by path. -B keeps this read-only. Does not enumerate USB devices.
edl_imports() {
    "$edl_python" -I -B - "$edl_host" "$1" 2>&1 <<'PYTHON'
import sys
sys.path.insert(0, sys.argv[1])
import usb.core
import usb.backend.libusb1
from edlclient.Library.Connection.usblib import usb_class
from edlclient.Library.firehose_client import firehose_client
if usb.backend.libusb1.get_backend(find_library=lambda _: sys.argv[2]) is None:
    sys.exit("PyUSB cannot load " + sys.argv[2])
PYTHON
}

# --- check -----------------------------------------------------------------------

missing=0
ok() { printf 'ok       %s\n' "$*"; }
# problem DESCRIPTION NEXT_COMMAND...
problem() {
    missing=$((missing + 1))
    printf 'MISSING  %s\n' "$1"
    shift
    printf '           next: %s\n' "$@"
}
optional() {
    printf 'optional %s\n' "$1"
    shift
    printf '           next: %s\n' "$@"
}

check_rust() {
    local version component
    if ! has cargo || ! has rustc; then
        problem "Rust $min_rust or newer" "install rustup from https://rustup.rs, then open a new terminal"
        return
    fi
    # Resolved in the checkout, where rust-toolchain.toml applies.
    if ! version=$(cd "$root" && rustc --version 2>&1); then
        problem "Rust: $(printf '%s\n' "$version" | head -n 1)" \
            "rustup toolchain install stable --profile minimal --component rustfmt,clippy"
        return
    fi
    if ! awk -v have="$(printf '%s\n' "$version" | awk '{print $2}')" -v need="$min_rust" 'BEGIN {
            split(have, h, "."); split(need, n, ".")
            exit !(h[1] > n[1] || (h[1] == n[1] && h[2] + 0 >= n[2] + 0)) }'; then
        problem "Rust $min_rust or newer; found $version" "rustup update stable"
        return
    fi
    ok "$version"
    for component in fmt clippy; do
        (cd "$root" && cargo "$component" --version >/dev/null 2>&1) ||
            problem "cargo $component" "rustup component add rustfmt clippy"
    done
}

check_edl_client() {
    local head
    if [ ! -f "$edl_host/edl.py" ]; then
        problem "EDL client at $edl_host" \
            "git clone $edl_url $(quote "$edl_host")" \
            "git -C $(quote "$edl_host") checkout $edl_commit"
        return
    fi
    head=$(git -C "$edl_host" rev-parse HEAD 2>/dev/null) || head="not a Git checkout"
    if [ "$head" != "$edl_commit" ]; then
        problem "EDL client at the pinned commit; $edl_host is at $head" \
            "git -C $(quote "$edl_host") fetch origin && git -C $(quote "$edl_host") checkout $edl_commit"
    elif [ -n "$(git -C "$edl_host" status --porcelain)" ]; then
        problem "clean EDL client; the installer refuses local changes in $edl_host" \
            "git -C $(quote "$edl_host") status"
    else
        ok "EDL client at ${edl_commit:0:12} ($edl_host)"
    fi
}

check_edl_python() {
    local output library requirements
    requirements="$(quote "$edl_python") -m pip install -r $(quote "$edl_host/requirements.txt")"
    if [ ! -x "$edl_python" ]; then
        problem "EDL Python environment at $edl_venv" \
            "$(quote "${python:-python3}") -m venv $(quote "$edl_venv")" "$requirements"
    elif ! python_is_supported "$edl_python"; then
        problem "Python 3.10 or newer in $edl_venv" \
            "move that environment away, then: $(quote "${python:-python3}") -m venv $(quote "$edl_venv")" \
            "$requirements"
    elif [ ! -f "$edl_host/edl.py" ] || ! library=$(libusb_path); then
        problem "EDL Python environment: cannot be tested without the EDL client and libusb" \
            "fix those first, then run this check again"
    elif ! output=$(edl_imports "$library"); then
        problem "EDL Python environment: $(printf '%s\n' "$output" | tail -n 1)" "$requirements"
    else
        ok "EDL Python environment, PyUSB with $library ($edl_python)"
    fi
}

check_keys() {
    local name file
    for name in $key_names; do
        file=$keys/$name
        if [ ! -f "$file" ]; then
            problem "AVB test key $file" \
                "mkdir -p $(quote "$keys") && curl -fsS '$key_url/$name?format=TEXT' | base64 -D -o $(quote "$file")"
        elif [ "$(sha256 "$file")" != "$(key_sha256 "$name")" ]; then
            problem "AOSP's $name; $file is a different file" \
                "move that file away, then: $setup_command"
        else
            ok "AVB test key $file"
        fi
    done
}

run_check() {
    local python='' path
    missing=0
    printf 'Host tools directory: %s\n\n' "$host_dir"

    if has_clt; then ok "Xcode Command Line Tools"; else
        problem "Xcode Command Line Tools (C linker, git)" "xcode-select --install"
    fi
    check_rust
    if has brew; then ok "Homebrew ($(command -v brew))"; else
        problem "Homebrew" "install it from https://brew.sh"
    fi
    if python=$(find_python); then
        ok "$("$python" --version) ($python)"
        if has python3 && ! python_is_supported python3; then
            echo "           note: python3 on PATH is older than 3.10; pass gb-install --python $(quote "$edl_python")"
        fi
    else
        problem "Python 3.10 or newer (Apple's python3 is older)" "brew install python"
    fi
    if has openssl; then ok "$(openssl version | cut -d'(' -f1) ($(command -v openssl))"; else
        problem "OpenSSL" "brew install openssl"
    fi
    if path=$(libusb_path); then ok "libusb ($path)"; else problem "libusb" "brew install libusb"; fi
    if has 7zz; then ok "7zz ($(command -v 7zz))"; else problem "7zz" "brew install sevenzip"; fi
    if path=$(find_adb); then ok "adb ($path)"; else
        problem "adb" "brew install --cask android-platform-tools"
    fi
    if has_clt; then
        check_edl_client
        check_edl_python
    fi
    check_keys

    if ! has docker; then
        optional "Docker, for ./scripts/check.sh --docker" "brew install colima docker" \
            "colima start --cpu 6 --memory 6"
    elif ! docker info >/dev/null 2>&1; then
        optional "Docker is installed but not running" "colima start --cpu 6 --memory 6"
    else
        ok "Docker, for ./scripts/check.sh --docker"
    fi

    echo
    if [ "$missing" -gt 0 ]; then
        echo "$missing required item(s) missing."
        if [ "$mode" = check ]; then
            echo "Run the commands above, or let this script do it: $setup_command"
        fi
        return 1
    fi
    echo "This Mac is ready. Not checked: the stock programmer xbl_s_devprg_ns.melf, which"
    echo "installs need and only your matching stock firmware provides."
}

# --- setup -----------------------------------------------------------------------

run() { printf '+'; printf ' %q' "$@"; echo; "$@"; }

run_setup() {
    local packages=() python name
    has_clt || die "install the Xcode Command Line Tools first: xcode-select --install"

    has openssl || packages+=(openssl)
    libusb_path >/dev/null || packages+=(libusb)
    has 7zz || packages+=(sevenzip)
    find_python >/dev/null || packages+=(python)
    if [ "${#packages[@]}" -gt 0 ] || ! find_adb >/dev/null; then
        has brew || die "install Homebrew first: https://brew.sh"
        [ "${#packages[@]}" -eq 0 ] || run brew install "${packages[@]}"
        find_adb >/dev/null || run brew install --cask android-platform-tools
    fi

    mkdir -p "$host_dir" "$keys"
    # Finish downloads here first, so that an interrupted run leaves nothing
    # half-done in place. Global, because the trap runs after this function.
    temporary=$(mktemp -d "$host_dir/.setup.XXXXXX")
    trap 'rm -rf -- "$temporary"' EXIT
    if [ ! -e "$edl_host" ]; then
        run git clone --quiet "$edl_url" "$temporary/edl-host"
        run git -C "$temporary/edl-host" checkout --quiet "$edl_commit"
        run mv "$temporary/edl-host" "$edl_host"
    fi
    if [ ! -e "$edl_venv" ]; then
        python=$(find_python) || die "Python 3.10 or newer not found; open a new terminal and retry"
        run "$python" -m venv "$edl_venv"
    fi
    if [ -f "$edl_host/requirements.txt" ] && python_is_supported "$edl_python" &&
        ! edl_imports "$(libusb_path)" >/dev/null; then
        run "$edl_python" -m pip install --quiet --disable-pip-version-check -r "$edl_host/requirements.txt"
    fi
    for name in $key_names; do
        [ ! -e "$keys/$name" ] || continue
        printf '+ download %s\n' "$keys/$name"
        curl -fsS "$key_url/$name?format=TEXT" | base64 -D >"$temporary/$name"
        [ "$(sha256 "$temporary/$name")" = "$(key_sha256 "$name")" ] ||
            die "$name from AOSP does not have the expected SHA-256"
        mv "$temporary/$name" "$keys/$name"
    done
    echo
}

if [ "$mode" = setup ]; then run_setup; fi
run_check
