#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."

usage() {
    cat <<'USAGE'
Usage: scripts/check.sh [--docker]

Without options: the full check on Linux; on macOS, everything macOS can run,
followed by a list of what still needs Linux.

  --docker  Run the full Linux check in a Rust container instead (Docker or
            Colima). Streams the Git working tree, including uncommitted and
            untracked files but not ignored ones, so no bind mount is needed.

Environment:
  GB_CHECK_DOCKER_IMAGE  Container image (default: rust:1-bookworm)
  CARGO_BUILD_JOBS       Parallel jobs; lower it if the Docker VM runs out of memory
  GB_PYTHON              Python 3.10+ for host tests (inside --docker: container Python)
  GB_HOST_DIR            Directory with edl-python (default: beside this checkout)
USAGE
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# The reference check. --docker and CI run exactly this.
linux_check() {
    cargo fmt --all -- --check
    cargo clippy --workspace --all-targets --locked -- -D warnings
    cargo test --workspace --locked --no-fail-fast
    cargo test --locked -p gb-boot-logger --example crosvm_runtime_adapter --example terminal_mount_worker
    cargo build --release --locked -p gb-cli -p gb-installer
    shell_syntax
    virglrenderer_tests
    phone_link_tests
    play_certification_tests
}

# --- Linux check in a container ----------------------------------------------

source_files() {
    # Skip tracked files deleted from the working tree; tar would fail on them.
    git ls-files -z --cached --others --exclude-standard |
        while IFS= read -r -d '' path; do
            if [ -e "$path" ] || [ -L "$path" ]; then printf '%s\0' "$path"; fi
        done
}

docker_check() {
    local image=${GB_CHECK_DOCKER_IMAGE:-rust:1-bookworm}
    local options=(--rm --interactive --init
        --volume googlebookos-check-registry:/usr/local/cargo/registry
        --volume googlebookos-check-target:/target
        --env CARGO_TARGET_DIR=/target --env CARGO_TERM_COLOR=always)
    command -v docker >/dev/null 2>&1 || die "docker not found; on macOS: brew install colima docker"
    docker info >/dev/null 2>&1 ||
        die "the Docker daemon is not reachable; with Colima: colima start --cpu 6 --memory 6"
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "--docker needs a Git checkout"
    if [ -n "${CARGO_BUILD_JOBS:-}" ]; then options+=(--env CARGO_BUILD_JOBS); fi

    printf 'Running the full Linux check in %s\n' "$image"
    # Cargo trusts file times, and other checkouts share the cached build. So hold
    # a lock, then extract with current times (tar -m): this workspace is always
    # rebuilt and only its dependencies are reused.
    source_files | COPYFILE_DISABLE=1 tar --null --no-xattrs -T - -cf - |
        docker run "${options[@]}" "$image" bash -euc '
            exec 9>/target/.check.lock
            flock 9
            mkdir /work
            tar -xmf - --no-same-owner -C /work
            cd /work
            # The image already is a stable toolchain; do not download another.
            RUSTUP_TOOLCHAIN=$(rustup default | cut -d" " -f1)
            export RUSTUP_TOOLCHAIN
            rustup --quiet component add rustfmt clippy
            printf "Checking Linux %s with %s\n" "$(uname -m)" "$(rustc --version)"
            exec ./scripts/check.sh
        '
}

# --- macOS check ---------------------------------------------------------------

# These call Linux-only syscalls and do not compile on macOS.
LINUX_ONLY_CRATE=gb-boot-logger
LINUX_ONLY_EXAMPLES="
gb-tools/guest_accept_load
gb-tools/guest_venus_profile
gb-tools/trace_owned_virtgpu
"
# These compile, but need gb_core::publish_directory, which uses renameat2 and
# has no macOS implementation. They still run, to notice when that changes.
LINUX_ONLY_TESTS="
clean_room_publication_is_reproducible
changed_inputs_invalidate_cache_and_destination_is_preserved
end_to_end_extract_cache_offline_validate_and_block_flash
public_export::tests::dirty_selected_worktree_staged_addition_and_index_refused_but_unselected_dirty_allowed
public_export::tests::executable_mode_normalizes_and_special_worktree_bits_do_not_leak
public_export::tests::explicit_exclusions_allow_known_private_subtrees_and_private_literals_stay_private
public_export::tests::exports_only_committed_selected_text_deterministically_without_history_or_host_identity
range_delta::tests::staged_ranges_reconstruct_complete_partition_and_preserve_source
rom_release::tests::cached_archives_survive_missing_raw_sources_and_reject_corruption
rom_release::tests::changed_images_are_rebuilt_while_other_archives_are_reused
rom_release::tests::deterministic_assets_roundtrip_and_do_not_expose_input_paths
"

FAILED_STEPS=()

# Unlike the Linux check, continue after a failure and report all of them.
step() {
    local name=$1
    shift
    printf '\n==> %s\n' "$name"
    if ! "$@"; then
        printf 'FAILED: %s\n' "$name" >&2
        FAILED_STEPS+=("$name")
    fi
}

find_python() {
    local candidate
    local candidates=(python3 "${GB_HOST_DIR:-..}/edl-python/bin/python"
        python3.14 python3.13 python3.12 python3.11 python3.10)
    if [ -n "${GB_PYTHON:-}" ]; then candidates=("$GB_PYTHON"); fi
    for candidate in "${candidates[@]}"; do
        if "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 10))' >/dev/null 2>&1; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# Includes the ignored tests: they need only Python 3 and OpenSSL. Each runs in its
# own process. As threads of one process, a command started by one test can briefly
# inherit another's work-directory lock, which then looks like a second installer.
installer_tests() {
    local tests result=0
    cargo test --locked -p gb-installer --lib --bins || result=1
    tests=$(cargo test --quiet --locked -p gb-installer --test device_install -- --list --include-ignored |
        sed -n 's/: test$//p')
    [ -n "$tests" ] || { echo "no device_install tests found" >&2; return 1; }
    printf '%s\n' "$tests" | xargs -P 4 -I '{}' \
        cargo test --quiet --locked -p gb-installer --test device_install -- --include-ignored --exact '{}' ||
        result=1
    return "$result"
}

bridge_tests() {
    local python
    python=$(find_python) || {
        echo "${GB_PYTHON:-Python} is not Python 3.10 or newer; run ./scripts/setup-macos-host.sh" >&2
        return 1
    }
    PYTHONDONTWRITEBYTECODE=1 "$python" -m unittest discover -s tests -p test_edl_installer_bridge.py
}

run_host_test() {
    local python
    python=$(find_python) || { echo "Python 3.10+ required for $1" >&2; return 1; }
    printf 'Running %s\n' "$1"
    PYTHONDONTWRITEBYTECODE=1 "$python" "$1"
}

virglrenderer_tests() {
    local test=tests/virglrenderer_drafts/run_tests.py
    if [ -f "$test" ]; then run_host_test "$test"; else echo "SKIP: $test is absent"; fi
}

play_certification_tests() {
    local python
    python=$(find_python) || {
        echo "Python 3.10+ required for the Play certification tests" >&2
        return 1
    }
    PYTHONDONTWRITEBYTECODE=1 "$python" -m unittest discover -s tests \
        -p test_play_certification.py
}

phone_link_tests() {
    local test=crates/gb-framework/src/phone_link_ui_probe/host_tests.py
    # macOS may have launchers on PATH even when there is no installed JDK.
    if [ ! -f "$test" ]; then
        echo "SKIP: $test is absent"
    elif javac -version >/dev/null 2>&1 && java -version >/dev/null 2>&1; then
        run_host_test "$test"
    else
        echo "SKIP: $test needs javac and java"
    fi
}

shell_syntax() {
    local file first count=0 result=0
    # Keep checking sourced *.sh files too. Executable shell entry points can
    # lack an extension, and scripts/ also contains Python and other languages.
    find scripts crates patches -type f \( -name '*.sh' -o -path 'scripts/*' \) -print0 | (
        while IFS= read -r -d '' file; do
            if [[ $file != *.sh ]]; then
                [ -x "$file" ] || continue
                IFS= read -r first < "$file" || [ -n "$first" ] || continue
                [[ $first =~ ^#!.*[[:space:]/](ba|da|k|z)?sh([[:space:]]|$) ]] || continue
            fi
            bash -n "$file" || result=1
            count=$((count + 1))
        done
        printf 'Shell syntax: %d files checked\n' "$count"
        exit "$result"
    )
}

# Report the outcome of the tests the main run skipped. Never fails the check:
# Linux is the reference for them.
linux_only_test_report() {
    local output name
    # Without names, Cargo would run every test.
    [ -n "${LINUX_ONLY_TESTS//[[:space:]]/}" ] || return 0
    # shellcheck disable=SC2086
    output=$(cargo test --locked --no-fail-fast -p gb-build -p gb-cli \
        --lib --test offline_pipeline -- --exact $LINUX_ONLY_TESTS 2>&1) || true
    for name in $LINUX_ONLY_TESTS; do
        case "$output" in
            *"test $name ... ok"*)
                echo "  test $name: now passes on macOS; remove it from LINUX_ONLY_TESTS" ;;
            *"test $name ... FAILED"*)
                echo "  test $name" ;;
            *)
                echo "  test $name: did not run; renamed, removed or not compiling" ;;
        esac
    done
}

macos_check() {
    local name path crate
    # Some code rejects paths through symlinks, and macOS's /var is one.
    TMPDIR=$(cd -- "${TMPDIR:-/tmp}" && pwd -P)
    export TMPDIR

    # Cargo cannot exclude single examples, so name the portable ones.
    local tools_examples=() framework_examples=()
    for path in crates/gb-tools/examples/*.rs crates/gb-framework/examples/*.rs; do
        crate=${path#crates/}
        crate=${crate%%/*}
        name=$(basename "$path" .rs)
        case "$LINUX_ONLY_EXAMPLES" in *"
$crate/$name
"*) continue ;; esac
        case "$crate" in
            gb-tools) tools_examples+=(--example "$name") ;;
            gb-framework) framework_examples+=(--example "$name") ;;
        esac
    done
    local skip=()
    for name in $LINUX_ONLY_TESTS; do skip+=(--skip "$name"); done

    step "Format" cargo fmt --all -- --check
    step "Clippy: portable crates" cargo clippy --workspace --all-targets --locked \
        --exclude "$LINUX_ONLY_CRATE" --exclude gb-tools --exclude gb-framework -- -D warnings
    step "Clippy: gb-tools" cargo clippy --locked -p gb-tools \
        --lib --bins --tests "${tools_examples[@]}" -- -D warnings
    step "Clippy: gb-framework" cargo clippy --locked -p gb-framework \
        --lib --bins --tests "${framework_examples[@]}" -- -D warnings
    step "Tests: portable crates" cargo test --workspace --locked --no-fail-fast \
        --exclude "$LINUX_ONLY_CRATE" --exclude gb-installer --lib --bins --tests -- --exact ${skip[@]+"${skip[@]}"}
    step "Tests: gb-installer with simulated EDL" installer_tests
    step "Tests: Python EDL bridge" bridge_tests
    step "Tests: virglrenderer drafts" virglrenderer_tests
    step "Tests: Phone Link UI probe" phone_link_tests
    step "Tests: Play certification" play_certification_tests
    step "Shell syntax" shell_syntax
    step "Release build" cargo build --release --locked -p gb-cli -p gb-installer

    printf '\n==> Not covered on macOS\n'
    echo "  crate $LINUX_ONLY_CRATE (bin, tests and all examples)"
    for name in $LINUX_ONLY_EXAMPLES; do echo "  example $name"; done
    linux_only_test_report
    echo "Run ./scripts/check.sh --docker, or push and let CI check them on Linux."

    if [ "${#FAILED_STEPS[@]}" -gt 0 ]; then
        printf '\nmacOS check FAILED:\n' >&2
        printf '  %s\n' "${FAILED_STEPS[@]}" >&2
        return 1
    fi
    printf '\nmacOS check passed.\n'
}

case "${1-}" in
    -h | --help) usage ;;
    --docker) docker_check ;;
    '')
        if [ "$(uname -s)" = Darwin ]; then macos_check; else linux_check; fi
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac
