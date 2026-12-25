//! Exercise the adapter's actual exec environment without a VMM or a device.
use std::{
    ffi::OsStr,
    fs,
    os::unix::{ffi::OsStrExt, fs::PermissionsExt},
    path::{Path, PathBuf},
    process::Command,
    sync::{Mutex, OnceLock},
};

const PROOF: &str = "GB_ANDROID_IMAGE_LINEAR_PROOF_V1";
const TOKEN: &str = "venus-dedicated-linear-v1";
const DEFAULT: &str = "crosvm_debian";

// Cargo only provides CARGO_BIN_EXE_* for binary targets. Ask it for the
// example's executable once, including when running just this integration test.
fn adapter() -> &'static Path {
    static EXE: OnceLock<PathBuf> = OnceLock::new();
    EXE.get_or_init(|| {
        let build = Command::new(env!("CARGO"))
            .current_dir(env!("CARGO_MANIFEST_DIR"))
            .args([
                "build",
                "--quiet",
                "--locked",
                "--example",
                "crosvm_runtime_adapter",
                "--message-format=json-render-diagnostics",
            ])
            .output()
            .unwrap();
        assert!(
            build.status.success(),
            "{}",
            String::from_utf8_lossy(&build.stderr)
        );
        String::from_utf8(build.stdout)
            .unwrap()
            .lines()
            .find_map(|line| {
                let item: serde_json::Value = serde_json::from_str(line).unwrap();
                if item["target"]["name"] == "crosvm_runtime_adapter" {
                    return item["executable"].as_str().map(PathBuf::from);
                }
                None
            })
            .expect("Cargo did not report the runtime adapter executable")
    })
}

fn check(name: Option<&str>, request: Option<&OsStr>, expected: &str) {
    // Serialize executable creation + fork/exec across test threads so Linux
    // cannot inherit an open writable fd across a concurrent fork (ETXTBSY).
    static EXEC_LOCK: Mutex<()> = Mutex::new(());
    let _guard = EXEC_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let dir = tempfile::tempdir().unwrap();
    let exe = dir.path().join("crosvm");
    fs::copy(adapter(), &exe).unwrap();
    for target in ["runtime/bin/crosvm", "fallback/crosvm"] {
        let child = dir.path().join(target);
        fs::create_dir_all(child.parent().unwrap()).unwrap();
        fs::write(
            &child,
            r#"#!/bin/sh
printf '%s/%s' "${GB_ANDROID_IMAGE_BRIDGE_V1-unset}" "${GB_ANDROID_IMAGE_LINEAR_PROOF_V1-unset}"
"#,
        )
        .unwrap();
        fs::set_permissions(child, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let mut cmd = Command::new(exe);
    cmd.env_clear()
        .env("GB_ANDROID_IMAGE_BRIDGE_V1", "unrelated")
        .args(["run", "--mem=2048", "--gpu=mode=gfxstream"]);
    if let Some(name) = name {
        cmd.args(["--name", name]);
    }
    if let Some(request) = request {
        cmd.env(PROOF, request);
    }
    let output = cmd.output().unwrap();
    assert!(output.status.success(), "{output:?}");
    assert_eq!(output.stdout, expected.as_bytes(), "{name:?} {request:?}");
}

#[test]
fn default_bridge_does_not_enable_the_draft() {
    check(Some(DEFAULT), None, "diagnostic-linear-v1/unset");
}

#[test]
fn exact_opt_in_enables_the_proof_with_the_bridge() {
    check(
        Some(DEFAULT),
        Some(OsStr::new(TOKEN)),
        "diagnostic-linear-v1/venus-dedicated-linear-v1",
    );
}

#[test]
fn malformed_and_non_unicode_values_are_removed() {
    for value in [
        OsStr::new(""),
        OsStr::new("1"),
        OsStr::new("true"),
        OsStr::new("venus-dedicated-linear-v1 "),
        OsStr::new("VENUS-DEDICATED-LINEAR-V1"),
        OsStr::new("venus-dedicated-linear-v10"),
        OsStr::from_bytes(b"venus-dedicated-linear-v1\xff"),
    ] {
        check(Some(DEFAULT), Some(value), "diagnostic-linear-v1/unset");
    }
}

#[test]
fn even_an_exact_opt_in_is_removed_for_other_profiles() {
    for name in [
        None,
        Some("unrelated"),
        Some("crosvm_debian-extra"),
        Some("crosvm_gb-runtime-share-probe-1"),
    ] {
        check(name, Some(OsStr::new(TOKEN)), "unset/unset");
    }
}
