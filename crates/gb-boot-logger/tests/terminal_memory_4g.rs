//! End-to-end host contract for the draft 4096 MiB Terminal path. Applies the
//! draft patches to temporary copies of the retained sources, runs the actual
//! patched code in host models, and feeds the pool driver's own report to the
//! adapter's policy. No device, kernel build or firmware is involved.
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
    process::Command,
};

#[path = "../examples/support/terminal_memory.rs"]
mod terminal_memory;
use terminal_memory::{PoolInfo, decide, mem_total_kib, probe};

const KERNEL: &str = "patches/tb710fu/kernel/gunyah-terminal-4g.patch";
const MODEL: &str = "patches/tb710fu/kernel/gunyah-terminal-4g-model.patch";
const VMM: &str = "patches/tb710fu/crosvm/terminal-4g.patch";

fn repo() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../..")
}
fn read(path: &str) -> String {
    fs::read_to_string(repo().join(path)).unwrap_or_else(|e| panic!("{path}: {e}"))
}
fn sha256(text: &str) -> String {
    Sha256::digest(text)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
fn put(path: PathBuf, text: &str) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, text).unwrap();
}
fn run(command: &mut Command) -> String {
    let output = command.output().unwrap();
    assert!(
        output.status.success(),
        "{command:?}\n{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}

/// The part of `patch` for one target file, without its two header lines.
fn section<'a>(patch: &'a str, target: &str) -> &'a str {
    let header = format!("--- a/{target}\n+++ b/{target}\n");
    let body = patch.split_once(&header).expect("target in patch").1;
    body.split_once("\n--- a/")
        .map_or(body, |(section, _)| &body[..=section.len()])
}

/// Exact application: every context line at its stated position, no fuzz.
fn apply(source: &str, hunks: &str, reverse: bool) -> String {
    let (removed, added) = if reverse { ('+', '-') } else { ('-', '+') };
    let source: Vec<_> = source.split_inclusive('\n').collect();
    let mut output = String::new();
    let mut next = 0;
    for line in hunks.split_inclusive('\n') {
        if let Some(header) = line.strip_prefix("@@ ") {
            let range = header.split(' ').nth(usize::from(reverse)).unwrap();
            let start: usize = range[1..].split(',').next().unwrap().parse().unwrap();
            output.extend(source[next..start - 1].iter().copied());
            next = start - 1;
            continue;
        }
        let (kind, text) = (line.chars().next().unwrap(), &line[1..]);
        assert!(matches!(kind, ' ' | '-' | '+'), "{line:?}");
        if kind == ' ' || kind == removed {
            assert_eq!(source[next], text, "context mismatch at {}", next + 1);
            next += 1;
        }
        if kind == ' ' || kind == added {
            output.push_str(text);
        }
    }
    output.extend(source[next..].iter().copied());
    output
}

fn patched(patch: &str, target: &str, retained: &str) -> String {
    apply(&read(retained), section(&read(patch), target), false)
}

#[test]
fn drafts_match_their_manifest_and_apply_exactly_to_the_retained_sources() {
    let manifest: serde_json::Value =
        serde_json::from_str(&read("patches/tb710fu/terminal/terminal-4g-source.json")).unwrap();
    assert_eq!(manifest["status"], "draft_not_adopted");
    let patches = manifest["patches"].as_object().unwrap();
    assert_eq!(patches.len(), 3);
    for (name, record) in patches {
        let patch = read(name);
        assert_eq!(record["sha256"], sha256(&patch), "{name}");
        let files = record["files"].as_object().unwrap();
        assert_eq!(patch.matches("\n+++ b/").count(), files.len());
        for (target, file) in files {
            let Some(retained) = file["retained_source"].as_str() else {
                assert_eq!(target, "droidvm-shim/src/main.rs");
                continue;
            };
            let before = read(retained);
            assert_eq!(file["before_sha256"], sha256(&before), "{retained}");
            let after = apply(&before, section(&patch, target), false);
            assert_eq!(file["after_sha256"], sha256(&after), "{target}");
            assert_eq!(apply(&after, section(&patch, target), true), before);
        }
    }
}

#[test]
fn shim_hunk_changes_only_the_byte_budget_shown_by_the_v4_patch() {
    let draft = read(VMM);
    let hunk = section(&draft, "droidvm-shim/src/main.rs");
    let v4 = read("patches/tb710fu/crosvm/streamed-parcel-acceptance-v4.patch");
    // Every line the draft expects is a line v4 leaves in the file.
    let result: String = section(&v4, "droidvm-shim/src/main.rs")
        .split_inclusive('\n')
        .filter(|l| l.starts_with([' ', '+']))
        .map(|l| &l[1..])
        .collect();
    let expected: String = hunk
        .split_inclusive('\n')
        .filter(|l| l.starts_with([' ', '-']))
        .map(|l| &l[1..])
        .collect();
    assert_eq!(result.matches(&expected).count(), 1);
    assert!(expected.contains("Some(v) if v <= (2u64 << 30) => v,"));
    assert_eq!(hunk.lines().filter(|l| l.starts_with('+')).count(), 1);
    assert!(hunk.contains("+                Some(v) if v <= SHIM_MAX_WINDOW_BYTES => v,"));
}

#[test]
fn patched_vmm_modules_pass_their_own_tests() {
    let dir = tempfile::tempdir().unwrap();
    let path = |name: &str| dir.path().join(name);
    // The modules need only this much of the libc crate.
    put(
        path("libc.rs"),
        "pub use std::ffi::c_ulong;\nunsafe extern \"C\" { pub fn ioctl(fd: i32, request: c_ulong, ...) -> i32; }\n",
    );
    run(Command::new("rustc").current_dir(dir.path()).args([
        "--edition=2024",
        "--crate-type=rlib",
        "--crate-name=libc",
        "libc.rs",
    ]));
    for (name, retained) in [
        ("ram_pool.rs", "ram_pool.rs"),
        ("runtime_parcel_plan.rs", "runtime_parcel_plan.rs"),
        ("shim_abi.rs", "shim_abi_v4.rs"),
    ] {
        put(
            path(name),
            &patched(
                VMM,
                &format!("hypervisor/src/gunyah/{name}"),
                &format!("patches/tb710fu/crosvm/{retained}"),
            ),
        );
    }
    put(
        path("all.rs"),
        "#![allow(dead_code)]\nmod ram_pool;\nmod runtime_parcel_plan;\nmod shim_abi;\n\
         #[test]\nfn the_budgets_agree() {\n\
         let max = shim_abi::SHIM_MAX_WINDOW_BYTES;\n\
         let plan = |bytes| runtime_parcel_plan::ParcelPlan::new(bytes, 64 << 20, shim_abi::SHIM_MAX_PARCELS);\n\
         assert!(plan(max).is_ok() && plan(max + (2 << 20)).is_err());\n\
         assert_eq!(shim_abi::SHIM_ABI_VERSION, 4);\n}\n",
    );
    run(Command::new("rustc").current_dir(dir.path()).args([
        "--edition=2021",
        "--test",
        "--extern=libc=liblibc.rlib",
        "all.rs",
    ]));
    let report = run(&mut Command::new(path("all")));
    assert!(report.contains("9 passed; 0 failed"), "{report}");
}

/// Patched driver sources plus empty stand-ins for every kernel header.
fn kernel_tree() -> tempfile::TempDir {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path();
    let mut sources = String::new();
    for name in ["gb-runtime-share.c", "gb-runtime-share.h", "gb-ram-pool.c"] {
        let text = patched(
            KERNEL,
            &format!("drivers/virt/gunyah/{name}"),
            &format!("patches/tb710fu/kernel/{name}"),
        );
        put(root.join(name), &text);
        sources += &text;
    }
    let pool = patched(
        KERNEL,
        "include/linux/gb-gunyah-pool.h",
        "patches/tb710fu/kernel/gb-gunyah-pool.h",
    );
    sources += &pool;
    for header in sources
        .lines()
        .filter_map(|l| l.strip_prefix("#include <")?.strip_suffix('>'))
        // The C library's own errno values come from the real header.
        .filter(|header| *header != "linux/errno.h")
    {
        put(root.join("include").join(header), "");
    }
    put(root.join("include/linux/gb-gunyah-pool.h"), &pool);
    put(
        root.join("include/linux/ioctl.h"),
        "#include <asm-generic/ioctl.h>\n",
    );
    for name in ["vm_mgr.h", "rsc_mgr.h"] {
        put(root.join(name), "");
    }
    let core = repo().join("patches/tb710fu/kernel");
    for name in [
        "gb-pool-reclaim.h",
        "reserve-core/gh_defs.h",
        "reserve-core/gh_kernel_env.h",
        "reserve-core/gh_owner.c.inc",
        "reserve-core/gh_pool.c.inc",
    ] {
        put(
            root.join(name),
            &fs::read_to_string(core.join(name)).unwrap(),
        );
    }
    dir
}

fn compile(root: &Path, source: &str, flags: &[&str]) -> PathBuf {
    let output = root.join("model");
    run(Command::new("cc")
        .current_dir(root)
        .args(["-std=gnu11", "-Wall", "-Wextra", "-Werror"])
        .args(["-Wno-unused", "-Wno-unused-parameter", "-Wno-sign-compare"])
        .args(["-pthread", "-I", "include", source, "-o"])
        .arg(&output)
        .args(flags));
    output
}

#[test]
fn patched_share_driver_passes_the_extended_fault_model() {
    let dir = kernel_tree();
    for name in ["gunyah_runtime_share.c", "gunyah_runtime_share_mock.h"] {
        let target = format!("tests/{name}");
        put(dir.path().join(name), &patched(MODEL, &target, &target));
    }
    // The model has its own pool stand-in, so only the ioctl half is linked.
    put(dir.path().join("include/linux/gb-gunyah-pool.h"), "");
    let model = compile(
        dir.path(),
        "gunyah_runtime_share.c",
        &["-DGB_RUNTIME_SHARE_SOURCE=\"gb-runtime-share.c\""],
    );
    assert!(run(&mut Command::new(model)).contains("fault model passed"));
}

#[test]
fn adapter_policy_follows_the_patched_pool_drivers_own_report() {
    let dir = kernel_tree();
    put(
        dir.path().join("ram_pool_model.c"),
        include_str!("fixtures/ram_pool_model.c"),
    );
    let model = compile(dir.path(), "ram_pool_model.c", &[]);
    // RAM MiB, 2 MiB pages the boot-time fill can get, gb_vm_pool_mib.
    for (ram, pages, option, bind_4g, mib, reason) in [
        ("11400", "9999", "4096", 0, 4096, "host_and_pool_qualified"),
        ("11400", "2045", "4096", 0, 4096, "host_and_pool_qualified"),
        // Boot-time fragmentation leaves the window one page short.
        (
            "11400",
            "2044",
            "4096",
            -libc::ENOSPC,
            2048,
            "pool_pages_unavailable",
        ),
        // R2's pool size on a 12 GB unit.
        (
            "11400",
            "9999",
            "2048",
            -libc::ENOSPC,
            2048,
            "pool_below_4096_mib",
        ),
        // The same boot image on an 8 GB unit keeps a working 2 GiB pool.
        (
            "7500",
            "9999",
            "4096",
            -libc::ENOSPC,
            2048,
            "host_below_10_gib",
        ),
        // Invalid and absent options disable the pool and its report.
        (
            "11400",
            "9999",
            "4098",
            -libc::EOPNOTSUPP,
            2048,
            "pool_unreported",
        ),
        (
            "11400",
            "9999",
            "",
            -libc::EOPNOTSUPP,
            2048,
            "pool_unreported",
        ),
    ] {
        let mut command = Command::new(&model);
        command.args([ram, pages]);
        if !option.is_empty() {
            command.arg(option);
        }
        let line = run(&mut command);
        let field = |key: &str| -> i64 {
            line.split_whitespace()
                .find_map(|w| w.strip_prefix(key)?.strip_prefix('='))
                .unwrap_or_else(|| panic!("{key}: {line}"))
                .parse()
                .unwrap()
        };
        assert_eq!(field("bind2"), i64::from(bind_4g), "{line}");
        if field("info") == 0 {
            // Whatever happens to 4 GiB, the R2 window still binds.
            assert_eq!(field("bind1"), 0, "{line}");
        }
        let host = mem_total_kib(&format!(
            "MemTotal: {} kB\n",
            ram.parse::<u64>().unwrap() * 1024
        ));
        let decision = decide(host, || match field("info") {
            0 => Ok(PoolInfo {
                capacity_2m: field("capacity") as u32,
                available_2m: field("available") as u32,
                held_2m: field("held") as u32,
                max_window: field("max_window") as u64,
                ..PoolInfo::default()
            }),
            errno => Err(std::io::Error::from_raw_os_error(-errno as i32)),
        });
        assert_eq!((decision.mib(), decision.reason), (mib, reason), "{line}");
        // The adapter never grants a window the driver would refuse to bind.
        assert_eq!(decision.four_gib, field("bind2") == 0, "{line}");
    }
}

#[test]
fn a_machine_without_the_pool_device_keeps_2_gib() {
    assert!(!Path::new("/dev/gunyah_share").exists());
    let decision = probe();
    assert_eq!(decision.mib(), terminal_memory::BASE_MIB, "{decision:?}");
    assert!(mem_total_kib(&fs::read_to_string("/proc/meminfo").unwrap()).is_some());
}
