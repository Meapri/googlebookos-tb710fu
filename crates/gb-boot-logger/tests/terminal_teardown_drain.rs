//! Model monotonic time separately from Linux exec-boundary tests. No VM,
//! credentials, writable device or production probe override is needed.
use std::{cell::Cell, io, time::Duration};

#[path = "../examples/support/terminal_memory.rs"]
mod terminal_memory;
#[path = "../examples/support/terminal_teardown.rs"]
mod terminal_teardown;

use terminal_teardown::wait_for_drain;

fn busy() -> io::Result<()> {
    Err(io::Error::from_raw_os_error(libc::EBUSY))
}

#[test]
fn idle_needs_one_query_and_no_clock_or_sleep() {
    assert_eq!(
        wait_for_drain(
            || Ok(()),
            Duration::ZERO,
            || panic!("clock consulted"),
            |_| panic!("idle launch delayed"),
            0
        ),
        Ok(0)
    );
}

#[test]
fn legacy_hosts_are_unchanged_but_a_lost_probe_cannot_confirm_drain() {
    for errno in [
        libc::ENOENT,
        libc::ENOTTY,
        libc::EOPNOTSUPP,
        libc::EACCES,
        libc::EPERM,
    ] {
        let unavailable = || Err(io::Error::from_raw_os_error(errno));
        let zero = || Duration::ZERO;
        assert_eq!(
            wait_for_drain(unavailable, Duration::ZERO, zero, |_| panic!(), 0),
            Ok(0)
        );
        let mut inputs = [busy(), unavailable()].into_iter();
        assert_eq!(
            wait_for_drain(
                || inputs.next().unwrap(),
                Duration::from_secs(1),
                zero,
                |_| {},
                0
            ),
            Err("teardown_drain=query_failed")
        );
    }
    if !std::path::Path::new("/dev/gunyah_share").exists() {
        assert!(!terminal_memory::probe().four_gib);
        terminal_teardown::before_exec(|_| panic!("unexpected legacy diagnostic")).unwrap();
    }
}

#[test]
fn busy_then_drained_obeys_jitter_and_stops_at_the_first_clear_sample() {
    let run = |seed| {
        let mut seen = 0;
        let mut delays = Vec::new();
        let clock = Cell::new(Duration::ZERO);
        let result = wait_for_drain(
            || {
                seen += 1;
                match seen {
                    1..=5 => busy(),
                    6 => Ok(()),
                    _ => panic!("queried again after drain"),
                }
            },
            Duration::from_secs(1),
            || clock.get(),
            |delay| {
                let base = 8 << delays.len().min(3);
                assert!((base..2 * base).contains(&delay.as_millis()));
                delays.push(delay);
                clock.set(clock.get() + delay);
            },
            seed,
        );
        assert_eq!(result, Ok(5));
        assert_eq!(delays.len(), 5);
        delays
    };
    assert_ne!(run(0), run(u32::MAX));
}

#[test]
fn busy_cannot_extend_the_budget_even_with_a_stalled_or_oversleeping_clock() {
    for millis in [0, 1, 80, 5_000, 10_000] {
        let budget = Duration::from_millis(millis);
        let clock = Cell::new(Duration::ZERO);
        let result = wait_for_drain(
            busy,
            budget,
            || clock.get(),
            |d| {
                assert!(!d.is_zero() && d <= budget - clock.get());
                clock.set(clock.get() + d);
            },
            7,
        );
        assert_eq!(result, Err("teardown_drain=timeout"));
        assert_eq!(clock.get(), budget);
    }
    let mut attempts = 0;
    assert!(
        wait_for_drain(
            || {
                attempts += 1;
                busy()
            },
            Duration::from_secs(5),
            || Duration::ZERO,
            |_| {},
            1
        )
        .is_err()
    );
    assert!(attempts < 256);
    let now = Cell::new(Duration::ZERO);
    let mut inputs = [busy()].into_iter();
    assert!(
        wait_for_drain(
            || inputs.next().expect("late probe"),
            Duration::from_millis(20),
            || now.get(),
            |_| now.set(Duration::from_millis(21)),
            1
        )
        .is_err()
    );
}

#[cfg(all(target_os = "linux", target_env = "gnu"))]
mod exec {
    use std::{
        fs,
        os::unix::fs::PermissionsExt,
        path::{Path, PathBuf},
        process::{Command, Stdio},
    };

    fn command_ok(cmd: &mut Command) -> Vec<u8> {
        let output = cmd.output().unwrap();
        assert!(
            output.status.success(),
            "{cmd:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        output.stdout
    }

    /// Link device doubles only into a disposable copy of the real example.
    /// An isolated target dir keeps this binary out of all other builds.
    fn build_adapter(root: &Path) {
        let object = root.join("ioctl.o");
        command_ok(
            Command::new("cc")
                .args([
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-fPIC",
                    "-c",
                    "tests/fixtures/teardown_ioctl.c",
                    "-o",
                ])
                .arg(&object),
        );
        let build = command_ok(
            Command::new(env!("CARGO"))
                .args([
                    "rustc",
                    "--quiet",
                    "--locked",
                    "--example",
                    "crosvm_runtime_adapter",
                    "--message-format=json-render-diagnostics",
                    "--target-dir",
                ])
                .arg(root.join("target"))
                .args(["--", "-C", "link-arg=-Wl,--wrap=open64,--wrap=ioctl", "-C"])
                .arg(format!("link-arg={}", object.display())),
        );
        let exe = String::from_utf8(build)
            .unwrap()
            .lines()
            .find_map(|line| {
                let item: serde_json::Value = serde_json::from_str(line).unwrap();
                item["executable"].as_str().map(PathBuf::from)
            })
            .expect("adapter binary");
        for name in ["crosvm", "crosvm_minimal"] {
            fs::copy(&exe, root.join(name)).unwrap();
        }
        for name in [
            "runtime/bin/crosvm",
            "fallback/crosvm",
            "fallback/crosvm_minimal",
        ] {
            let path = root.join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(&path, "#!/bin/sh\necho native-$$\n").unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
        }
        fs::write(root.join("meminfo"), "MemTotal: 11600000 kB\n").unwrap();
    }

    #[test]
    fn actual_exec_is_single_shot_and_only_the_exact_original_profile_waits() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        build_adapter(root);
        for variant in ["crosvm", "crosvm_minimal"] {
            let launch = |name: Option<&str>, mib: &str, script: &str, budget: &str, code: i32| {
                let mut command = Command::new(root.join(variant));
                command
                    .env_clear()
                    .current_dir(root)
                    .env("FIXTURE_CHECKS", script)
                    .env("GB_TERMINAL_TEARDOWN_MS", budget)
                    .args([
                        "run",
                        "--mem",
                        mib,
                        "--gpu=mode=gfxstream",
                        "--params",
                        "opaque-private",
                    ])
                    .stdout(Stdio::piped())
                    .stderr(Stdio::piped());
                if let Some(name) = name {
                    if variant == "crosvm" {
                        command.arg(format!("--name={name}"));
                    } else {
                        command.args(["--name", name]);
                    }
                }
                let child = command.spawn().unwrap();
                let pid = child.id();
                let output = child.wait_with_output().unwrap();
                let stderr = String::from_utf8(output.stderr).unwrap();
                assert_eq!(
                    output.status.code(),
                    Some(code),
                    "{name:?} {script}: {stderr}"
                );
                assert!(!stderr.contains("opaque-private"));
                if code == 0 {
                    assert_eq!(output.stdout, format!("native-{pid}\n").as_bytes());
                } else {
                    assert!(output.stdout.is_empty(), "VMM ran on refusal");
                }
                let trace = stderr
                    .lines()
                    .filter_map(|s| s.strip_prefix("fixture_query="))
                    .collect::<String>();
                if script == "*" {
                    assert!(
                        !trace.is_empty() && trace.len() < 10 && trace.chars().all(|c| c == '*')
                    );
                } else {
                    assert_eq!(trace, script);
                }
                stderr
            };
            let terminal = Some("crosvm_debian");
            assert!(!launch(terminal, "2048", "I", "0", 0).contains("teardown_drain="));
            assert!(
                launch(terminal, "2048", "BBI", "1500", 0)
                    .contains("teardown_drain=drained retries=2")
            );
            assert!(
                launch(terminal, "4096", "lBI", "1500", 0).contains("effective_memory_mib=4096")
            );
            assert!(launch(terminal, "2048", "B", "0", 125).contains("teardown_drain=timeout"));
            assert!(launch(terminal, "2048", "*", "75", 125).contains("teardown_drain=timeout"));
            for script in ["N", "Un", "BN"] {
                assert!(
                    launch(terminal, "2048", script, "1500", 125)
                        .contains("teardown_drain=insufficient_pool")
                );
            }
            assert!(
                launch(terminal, "2048", "BE", "1500", 125).contains("teardown_drain=query_failed")
            );
            // Old kernels with just the count query, and R2 with neither.
            assert!(
                launch(terminal, "2048", "UdUa", "1500", 0)
                    .contains("teardown_drain=drained retries=1")
            );
            assert!(
                launch(terminal, "2048", "Um", "1500", 125).contains("teardown_drain=query_failed")
            );
            assert!(!launch(terminal, "2048", "Ur", "0", 0).contains("teardown_drain="));
            for name in [
                None,
                Some("crosvm_debian-extra"),
                Some("another-vm"),
                Some("crosvm_gb-runtime-share-probe-1"),
            ] {
                assert!(!launch(name, "2048", "", "0", 0).contains("teardown_drain="));
            }
            assert!(launch(terminal, "512", "", "0", 125).contains("selected memory"));
        }
    }
}
