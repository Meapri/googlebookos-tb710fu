//! Runs the real on-device Phone Link wrapper and AWK reducers against a
//! synthetic Android command surface. No device, account or real dump is used.
//! The owner here is user 10: Android hands out the lowest free ID from 10 up,
//! while the reducers were first written against a tablet whose owner is 11.
#![cfg(unix)]
use serde_json::{Value, json};
use std::{
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Output, Stdio},
};

const NONCE: &str = "0123456789abcdef0123456789abcdef";
const UID: &str = "1010131";

fn scripts() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../scripts/lib")
        .canonicalize()
        .unwrap()
}
fn reducer(name: &str) -> String {
    let path = scripts().join(format!("phone_link_{name}.awk"));
    path.to_str().unwrap().into()
}
fn json_of(output: &Output) -> Value {
    let text = String::from_utf8_lossy(&output.stdout);
    assert!(!text.contains("PRIVATE"), "{text}");
    serde_json::from_str(&text).unwrap_or_else(|e| panic!("{e}: {output:?}"))
}

struct Android {
    bin: tempfile::TempDir,
    env: Vec<(&'static str, &'static str)>,
}
impl Android {
    fn new(overrides: &[(&'static str, &'static str)]) -> Self {
        let bin = tempfile::tempdir().unwrap();
        let fake = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/support/fake-android.sh");
        for tool in ["cmd", "dumpsys", "getprop", "logcat", "timeout"] {
            std::os::unix::fs::symlink(&fake, bin.path().join(tool)).unwrap();
        }
        let mut env = vec![
            ("FAKE_HEADLESS", "true"),
            ("FAKE_MAIN", "10"),
            ("FAKE_FOREGROUND", "10"),
            ("FAKE_STATE", "RUNNING_UNLOCKED"),
            ("FAKE_UID", UID),
        ];
        env.extend_from_slice(overrides);
        Self { bin, env }
    }
    /// `bash` because the NUL-guarded modes need pipefail, which dash lacks.
    fn capture(&self, args: &[&str]) -> Output {
        Command::new("bash")
            .arg(scripts().join("phone_link_scalar_capture.sh"))
            .args(args)
            .env_clear()
            .env(
                "PATH",
                format!("{}:/usr/bin:/bin", self.bin.path().display()),
            )
            .envs(self.env.iter().copied())
            .output()
            .unwrap()
    }
    fn reduce(&self, mode: &str, script: &str, owner: &[&str]) -> Output {
        let script = reducer(script);
        self.capture(&[&[mode, NONCE, script.as_str()], owner].concat())
    }
}

#[test]
fn owner_report_names_why_a_profile_cannot_be_observed() {
    for (overrides, status, code) in [
        (&[][..], "owner_resolved", 0),
        // Donor boot strategy 1 returns a provisioned HSUM device to user 0.
        (&[("FAKE_FOREGROUND", "0")], "owner_not_foreground", 2),
        (&[("FAKE_STATE", "RUNNING_LOCKED")], "owner_locked", 2),
        (&[("FAKE_MAIN", "None")], "main_user_unresolved", 2),
        (&[("FAKE_MAIN", "0")], "main_user_refused", 2),
        (&[("FAKE_HEADLESS", "")], "headless_mode_unconfirmed", 2),
        (
            &[("FAKE_HEADLESS", "false")],
            "headless_mode_unconfirmed",
            2,
        ),
        (&[("FAKE_UID", "")], "target_uid_unresolved", 2),
        (&[("FAKE_UID", "1110131")], "target_uid_unresolved", 2),
        (&[("FAKE_UID", "1001000")], "target_uid_unresolved", 2),
    ] {
        let output = Android::new(overrides).capture(&["owner"]);
        assert_eq!(json_of(&output)["status"], status, "{overrides:?}");
        assert_eq!(output.status.code(), Some(code), "{overrides:?}");
    }
    assert_eq!(
        json_of(&Android::new(&[]).capture(&["owner"])),
        json!({"schema_version":1,"status":"owner_resolved","headless_system_user":true,
            "main_user":10,"foreground_user":10,"owner_unlocked":true,"target_uid":1010131,
            "raw_fields_exported":false})
    );
}

#[test]
fn every_mode_pairs_its_producer_with_the_matching_reducer() {
    let android = Android::new(&[]);
    for owner in [&["auto"][..], &["10", UID]] {
        for (mode, script, status) in [
            ("notification", "notification_state_v2", "title_observed"),
            (
                "activity-v2",
                "activity_headers_v2",
                "header_format_observed",
            ),
            ("activity-shape", "activity_shape", "shape_observed"),
            (
                "feature-log",
                "feature_log_counts_v2",
                "retained_log_counts_observed",
            ),
            (
                "permissions-streaming",
                "permission_grants_v2",
                "permission_scopes_observed",
            ),
            (
                "permissions-gms",
                "permission_grants_v2",
                "permission_scopes_observed",
            ),
        ] {
            let output = android.reduce(mode, script, owner);
            let value = json_of(&output);
            assert_eq!(value["status"], status, "{mode}: {value}");
            assert_eq!(output.status.code(), Some(0), "{mode}");
            match mode {
                "notification" => assert_eq!(value["state"], "discovering"),
                "activity-v2" => assert_eq!(value["owner_running_headers"], 1),
                "activity-shape" => {
                    assert_eq!(value["shapes"][0]["owner_user_fields"], 1);
                    assert_eq!(value["shapes"][0]["owner_uid_fields"], 1);
                }
                "feature-log" => assert_eq!(value["counts"]["multidevice_sync_disabled"], 1),
                _ => {
                    // The owner's denial, not the headless system user's grant.
                    assert_eq!(value["owner_user"], 10);
                    let scan = &value["permissions"][1];
                    assert_eq!(scan["name"], "android.permission.BLUETOOTH_SCAN");
                    assert_eq!(scan["runtime_owner10_granted"], false);
                }
            }
        }
    }
    // The real Android 16 header has uid/displayId, which the legacy reducer
    // cannot parse. It must stay an explicit unknown instead of a zero count.
    let legacy = android.reduce("activity", "activity_headers", &["auto"]);
    assert_eq!(json_of(&legacy)["status"], "header_format_unknown");
    assert_eq!(legacy.status.code(), Some(2));
}

#[test]
fn a_wrong_owner_is_never_reported_as_an_absent_notification() {
    let script = "notification_state_v2";
    let android = Android::new(&[]);
    let pinned = android.reduce("notification", script, &[]);
    assert_eq!(json_of(&pinned)["status"], "pinned_owner_mismatch");
    assert_eq!(json_of(&pinned)["main_user"], 10);
    assert_eq!(pinned.status.code(), Some(2));
    // The original tablet keeps working without naming its owner.
    let original = Android::new(&[
        ("FAKE_MAIN", "11"),
        ("FAKE_FOREGROUND", "11"),
        ("FAKE_UID", "1110128"),
    ]);
    let output = original.reduce("notification", script, &[]);
    assert_eq!(json_of(&output)["state"], "discovering");
    assert_eq!(output.status.code(), Some(0));

    let away = Android::new(&[("FAKE_FOREGROUND", "0")]);
    let output = away.reduce("notification", script, &["auto"]);
    assert_eq!(json_of(&output)["status"], "owner_not_foreground");
    assert_eq!(output.status.code(), Some(2));
    for owner in [
        &["10"][..],
        &["", ""],
        &["0", "10131"],
        &["10", "1110128"],
        &["010", UID],
        &["10", "1010131;id"],
        &["10", UID, "extra"],
    ] {
        let output = android.reduce("notification", script, owner);
        assert_eq!(output.status.code(), Some(2), "{owner:?}");
        assert!(output.stdout.is_empty(), "{owner:?}");
    }
}

fn awk(script: &str, variables: &[&str], input: &str) -> Output {
    let mut command = Command::new("awk");
    command.args(["-v", &format!("frame_nonce={NONCE}")]);
    for variable in variables {
        command.args(["-v", variable]);
    }
    let mut child = command
        .args(["-f", &reducer(script)])
        .env("LC_ALL", "C")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    // A refusal in BEGIN may close the pipe before the fixture is written.
    let _ = child.stdin.take().unwrap().write_all(input.as_bytes());
    child.wait_with_output().unwrap()
}

#[test]
fn reducers_refuse_empty_partial_or_foreign_owners_instead_of_assuming_the_pin() {
    let header = "ACTIVITY com.google.ambient.streaming/.multidevicesync.appcast.receiver.launcher.RemoteAppsLauncherActivity ab12 pid=1 userId=11 uid=1110128 displayId=N/A\n";
    for (script, trailer) in [
        ("activity_headers", "GB_PHONE_LINK_ACTIVITY_END_V1"),
        ("activity_headers_v2", "GB_PHONE_LINK_ACTIVITY_END_V2"),
        ("activity_shape", "GB_PHONE_LINK_ACTIVITY_SHAPE_END_V1"),
        ("notification_state_v2", "GB_PHONE_LINK_NOTIFICATION_END_V2"),
    ] {
        let input = format!("{header}{trailer} {NONCE} 0\n");
        // Omitting both keeps the original contract for existing callers.
        let status = json_of(&awk(script, &[], &input))["status"].clone();
        assert_ne!(status, "framing_refused", "{script}");
        for owner in [
            // $(failed lookup) expands to these, which must not become 11.
            &["owner_user=", "owner_uid="][..],
            &["owner_user=11"],
            &["owner_uid=1110128"],
            &["owner_user=11", "owner_uid="],
            &["owner_user=0", "owner_uid=10128"],
            &["owner_user=10", "owner_uid=1110128"],
            &["owner_user=10", "owner_uid=1001000"],
            &["owner_user=215", "owner_uid=21510128"],
            &["owner_user=None", "owner_uid=1010131"],
        ] {
            let output = awk(script, owner, &input);
            assert_eq!(
                json_of(&output)["status"],
                "framing_refused",
                "{script} {owner:?}"
            );
            assert_eq!(output.status.code(), Some(2), "{script} {owner:?}");
        }
    }
    for owner in [
        "owner_user=",
        "owner_user=0",
        "owner_user=215",
        "owner_user=PRIVATE",
    ] {
        let package = "expected_package=com.google.android.gms";
        let variables = [package, "input_nul_guarded=1", owner];
        let output = awk("permission_grants_v2", &variables, "Packages:\n");
        assert_eq!(
            json_of(&output)["status"],
            "format_or_scope_refused",
            "{owner}"
        );
    }
}
