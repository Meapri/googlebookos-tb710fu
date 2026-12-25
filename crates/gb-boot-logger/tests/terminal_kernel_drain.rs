//! Apply the standalone draft to the retained R2 driver sources. Compile the
//! patched C, including the real reserve core and original share fault cases.
#![cfg(target_os = "linux")]

use std::{fs, path::Path, process::Command};

fn run(command: &mut Command) {
    let output = command.output().unwrap();
    assert!(
        output.status.success(),
        "{command:?}\n{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    print!("{}", String::from_utf8_lossy(&output.stdout));
}

#[test]
fn patched_drivers_handle_busy_reacquisition_and_deferred_free() {
    let crate_root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let repo = crate_root.join("../..");
    let kernel = repo.join("patches/tb710fu/kernel");
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path();
    let driver = root.join("drivers/virt/gunyah");
    let include = root.join("include");
    fs::create_dir_all(driver.join("reserve-core")).unwrap();
    fs::create_dir_all(include.join("linux")).unwrap();
    let sources = [
        "drivers/virt/gunyah/gb-ram-pool.c",
        "drivers/virt/gunyah/gb-runtime-share.c",
        "drivers/virt/gunyah/gb-runtime-share.h",
        "include/linux/gb-gunyah-pool.h",
    ];
    for path in sources {
        let name = Path::new(path).file_name().unwrap();
        fs::copy(kernel.join(name), root.join(path)).unwrap();
    }
    for reverse in [false, true, false] {
        let mut apply = Command::new("git");
        apply
            .current_dir(root)
            .env("GIT_CEILING_DIRECTORIES", root)
            .args(["apply", "--whitespace=error"]);
        if reverse {
            apply.arg("--reverse");
        }
        run(apply.arg(kernel.join("draft-gunyah-teardown-drain.patch")));
        if reverse {
            for path in sources {
                let name = Path::new(path).file_name().unwrap();
                assert_eq!(
                    fs::read(root.join(path)).unwrap(),
                    fs::read(kernel.join(name)).unwrap()
                );
            }
        }
    }
    // Provide only the kernel header shims required by these translation units.
    for path in sources {
        let source = fs::read_to_string(root.join(path)).unwrap();
        for header in source
            .lines()
            .filter_map(|line| line.strip_prefix("#include <")?.strip_suffix('>'))
        {
            if matches!(header, "linux/errno.h" | "linux/gb-gunyah-pool.h") {
                continue;
            }
            let file = include.join(header);
            fs::create_dir_all(file.parent().unwrap()).unwrap();
            fs::write(file, "").unwrap();
        }
    }
    fs::write(
        include.join("linux/ioctl.h"),
        "#include <asm-generic/ioctl.h>\n",
    )
    .unwrap();
    for header in ["vm_mgr.h", "rsc_mgr.h"] {
        fs::write(driver.join(header), "").unwrap();
    }
    for name in [
        "gb-pool-reclaim.h",
        "reserve-core/gh_defs.h",
        "reserve-core/gh_kernel_env.h",
        "reserve-core/gh_pool.c.inc",
        "reserve-core/gh_owner.c.inc",
    ] {
        fs::copy(kernel.join(name), driver.join(name)).unwrap();
    }
    let fixtures = crate_root.join("tests/fixtures");
    let pool = fs::read_to_string(fixtures.join("ram_pool_model.c")).unwrap();
    fs::write(
        root.join("pool_env.h"),
        pool.split_once("#include \"gb-ram-pool.c\"").unwrap().0,
    )
    .unwrap();
    let original = fs::read_to_string(repo.join("tests/gunyah_runtime_share.c")).unwrap();
    fs::write(
        root.join("share_cases.h"),
        original
            .split_once("#include GB_RUNTIME_SHARE_SOURCE\n")
            .unwrap()
            .1
            // The original main uses C's implicit success return.
            .replace("int main(void)", "static void original_share_cases(void)"),
    )
    .unwrap();
    // The separate share fault model supplies its own pool callbacks.
    fs::create_dir_all(root.join("mock/linux")).unwrap();
    fs::write(root.join("mock/linux/gb-gunyah-pool.h"), "").unwrap();
    for source in [
        "teardown_pool.c",
        "teardown_share.c",
        "gunyah_pool_reclaim.c",
    ] {
        let mut cc = Command::new("cc");
        cc.current_dir(root).args([
            "-std=gnu11",
            "-g",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-Wno-unused",
            "-Wno-unused-parameter",
            "-Wno-sign-compare",
            "-pthread",
        ]);
        if source == "teardown_share.c" {
            cc.arg("-Imock");
        }
        if std::env::var("GB_TEARDOWN_SANITIZE").as_deref() == Ok("1") {
            cc.args([
                "-fsanitize=address,undefined",
                "-fno-sanitize-recover=all",
                "-fno-omit-frame-pointer",
            ]);
        }
        let tests = repo.join("tests");
        let input = if source == "gunyah_pool_reclaim.c" {
            tests.join(source)
        } else {
            fixtures.join(source)
        };
        run(cc
            .args(["-I.", "-Iinclude", "-Idrivers/virt/gunyah", "-I"])
            .arg(&tests)
            .arg(input)
            .args(["-o", "model"]));
        run(Command::new(root.join("model")).current_dir(root));
    }
}
