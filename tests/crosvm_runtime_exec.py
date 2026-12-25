#!/usr/bin/env python3
"""Host exec-boundary tests with fixture args, never firmware or a device."""
from pathlib import Path
import json
import os
import shutil
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[1]
HELPER = r'''
use std::os::unix::{ffi::OsStrExt, io::FromRawFd};
use std::io::Read;
fn hex(bytes: &[u8]) -> String { bytes.iter().map(|v| format!("{v:02x}")).collect() }
fn main() {
    println!("target={}", hex(std::env::current_exe().unwrap().as_os_str().as_bytes()));
    for (i, a) in std::env::args_os().enumerate() { println!("arg{i}={}", hex(a.as_bytes())); }
    println!("marker={}", std::env::var("GB_EXEC_MARKER").unwrap());
    println!("library={}", std::env::var("LD_LIBRARY_PATH").unwrap());
    println!("parcel={}", std::env::var("DROIDVM_SHIM_PARCEL_MB").unwrap());
    println!("gate={}", std::env::var("DROIDVM_PREPIN_CONTROL_DIR").unwrap_or_else(|_| "unset".into()));
    println!("pipe_gate={}", std::env::var("DROIDVM_PREPIN_PIPE_FD").unwrap_or_else(|_| "unset".into()));
    println!("pool={}", std::env::var("DROIDVM_RAM_POOL_REQUIRED").unwrap_or_else(|_| "unset".into()));
    println!("display={}", std::env::var("GB_AVF_DISPLAY_SERVICE").unwrap_or_else(|_| "unset".into()));
    println!("vulkan_driver={}", std::env::var("ANDROID_EMU_VK_LOADER_PATH").unwrap_or_else(|_| "unset".into()));
    println!("bridge={}", std::env::var("GB_ANDROID_IMAGE_BRIDGE_V1").unwrap_or_else(|_| "unset".into()));
    println!("proof={}", std::env::var("GB_ANDROID_IMAGE_LINEAR_PROOF_V1").unwrap_or_else(|_| "unset".into()));
    let fd: i32 = std::env::var("GB_EXEC_FD").unwrap().parse().unwrap();
    let mut file = unsafe { std::fs::File::from_raw_fd(fd) };
    let mut bytes = Vec::new(); file.read_to_end(&mut bytes).unwrap();
    println!("fd={}", hex(&bytes));
}
'''

DISPLAY_VALUES = {
    "display": b"2048",
    "display_name": b"debian",
    "display_label": b"android.crosvm.debian/0",
    "display_struct": b"name=legacy/0,screen=gpu-0,transport-cap=cpu",
}
PROOF_MODE = "venus-dedicated-linear-v1"


class RuntimeExec(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        work = tempfile.TemporaryDirectory(prefix="gb-runtime-exec-")
        cls.addClassCleanup(work.cleanup)
        # current_exe() resolves /var to /private/var on macOS.
        cls.base = base = Path(work.name).resolve()
        # Cargo supplies the actual probe and memory policy dependencies. Use
        # its reported executable instead of guessing the target/profile path.
        build = subprocess.run(
            ["cargo", "build", "--locked", "--quiet", "-p", "gb-boot-logger",
             "--example", "crosvm_runtime_adapter", "--message-format=json-render-diagnostics",
             "--target-dir", str(base / "target")],
            cwd=REPO, check=True, stdout=subprocess.PIPE, timeout=180,
        )
        adapter, = (
            item["executable"] for item in map(json.loads, build.stdout.splitlines())
            if item["reason"] == "compiler-artifact"
            and item["target"]["name"] == "crosvm_runtime_adapter" and item["executable"]
        )
        for variant in ["crosvm", "crosvm_minimal"]:
            shutil.copyfile(adapter, base / variant)
            (base / variant).chmod(0o700)
        (base / "helper.rs").write_text(HELPER)
        subprocess.run(
            ["rustc", "--edition=2024", "-Dwarnings", str(base / "helper.rs"),
             "-o", str(base / "helper")],
            cwd=REPO, check=True, timeout=30,
        )
        for name in ["fallback/crosvm", "fallback/crosvm_minimal", "runtime/bin/crosvm"]:
            path = base / name
            path.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(base / "helper", path)
            path.chmod(0o700)
        (base / "runtime/lib64").mkdir()

    def test_crosvm(self):
        self.check_variant("crosvm")

    def test_crosvm_minimal(self):
        self.check_variant("crosvm_minimal")

    def check_variant(self, variant):
        for case in ["passthrough", "default", *DISPLAY_VALUES, "probe64", "probe512"]:
            with self.subTest(case=case):
                self.check_exec(variant, case)

    def check_exec(self, variant, case):
        name = {
            "passthrough": b"unrelated",
            "probe64": b"crosvm_gb-runtime-share-probe-64",
            "probe512": b"crosvm_gb-runtime-share-probe-1",
        }.get(case, b"crosvm_debian")
        private = name == b"crosvm_debian"
        # Test a clean default and an explicit opt-in on both eligible and
        # ineligible profiles, regardless of the test runner's environment.
        opted_in = case != "default"
        arguments = [
            b"run", b"--name=" + name,
            b"--mem=512" if case == "probe512" else b"--mem=2048",
            b"--irqchip=kernel[allow-vgic-its=true]", b"--force-disable-readonly-mem",
            b"--gpu=mode=gfxstream", b"--net=tap-fd=12", b"--block=path=/proc/self/fd/9",
            b"--params", b"fixture-opaque-\xff",
        ]
        if case in DISPLAY_VALUES:
            arguments.extend([b"--cid=2048", b"--android-display-service=" + DISPLAY_VALUES[case]])
        with tempfile.TemporaryFile() as descriptor:
            descriptor.write(b"owned-inherited-descriptor")
            descriptor.seek(0)
            fd = descriptor.fileno()
            arguments.append(
                b"--serial=type=file,hardware=virtio-console,num=1,input=/proc/self/fd/" + str(fd).encode()
            )
            environment = dict(
                os.environ, GB_EXEC_MARKER="fixture-preserved", GB_EXEC_FD=str(fd),
                LD_LIBRARY_PATH="/fixture/unrelated", DROIDVM_SHIM_PARCEL_MB="128",
                DROIDVM_PREPIN_CONTROL_DIR="/fixture/unrelated-gate",
                DROIDVM_PREPIN_PIPE_FD="fixture-unrelated", DROIDVM_RAM_POOL_REQUIRED="fixture-unrelated",
                GB_AVF_DISPLAY_SERVICE="fixture-unrelated-display",
                ANDROID_EMU_VK_LOADER_PATH="/fixture/unrelated-vulkan",
                GB_ANDROID_IMAGE_BRIDGE_V1="fixture-unrelated-bridge",
                GB_ANDROID_IMAGE_LINEAR_PROOF_V1=PROOF_MODE,
            )
            if not opted_in:
                del environment["GB_ANDROID_IMAGE_LINEAR_PROOF_V1"]
            result = subprocess.run(
                [b"avf-custom-argv0", *arguments], executable=self.base / variant,
                env=environment, pass_fds=(fd,), capture_output=True, timeout=30,
            )
        self.assertEqual(result.returncode, 0, result.stderr[:2000])
        self.assertLess(len(result.stdout) + len(result.stderr), 65536)
        values = dict(line.split("=", 1) for line in result.stdout.decode().splitlines())
        target = self.base / "fallback" / variant if case == "passthrough" else self.base / "runtime/bin/crosvm"
        self.assertEqual(bytes.fromhex(values["target"]), os.fsencode(target))
        argc = sum(k.startswith("arg") for k in values)
        received = [bytes.fromhex(values[f"arg{i}"]) for i in range(argc)]
        self.assertEqual(received[0], b"avf-custom-argv0")
        self.assertEqual(values["marker"], "fixture-preserved")
        self.assertEqual(bytes.fromhex(values["fd"]), b"owned-inherited-descriptor")
        self.assertEqual(values["bridge"], "diagnostic-linear-v1" if private else "unset")
        self.assertEqual(values["proof"], PROOF_MODE if private and opted_in else "unset")
        if case == "passthrough":
            self.assertEqual(received[1:], arguments)
            self.assertEqual(values["library"], "/fixture/unrelated")
            self.assertEqual(values["parcel"], "128")
            self.assertEqual(values["gate"], "/fixture/unrelated-gate")
            self.assertEqual(values["pipe_gate"], "fixture-unrelated")
            self.assertEqual(values["pool"], "fixture-unrelated")
            self.assertEqual(values["display"], "fixture-unrelated-display")
            self.assertEqual(values["vulkan_driver"], "/fixture/unrelated-vulkan")
            self.assertEqual(result.stderr, b"")
            return

        for opaque in arguments[5:]:
            if private and opaque == b"--gpu=mode=gfxstream":
                self.assertIn(
                    b"--gpu=mode=gfxstream,vulkan=true,udmabuf=true,context-types=virgl:virgl2:venus",
                    received,
                )
                self.assertNotIn(opaque, received)
            elif (case in ["display_name", "display_label", "display_struct"]
                  and opaque == b"--android-display-service=" + DISPLAY_VALUES[case]):
                expected = b"name=2048,screen=gpu-0,transport-cap=cpu" if case == "display_struct" else b"2048"
                self.assertIn(b"--android-display-service=" + expected, received)
                self.assertNotIn(opaque, received)
            else:
                self.assertIn(opaque, received)
        self.assertNotIn(b"--force-disable-readonly-mem", received)
        self.assertIn(b"--irqchip=kernel", received)
        self.assertIn(b"--hypervisor=gunyah", received)
        self.assertIn(b"--protected-vm-pseudo-unprotected", received)
        self.assertEqual(values["library"], str(self.base / "runtime/lib64") + ":/fixture/unrelated")
        self.assertEqual(values["parcel"], "16" if case == "probe512" else "64")
        self.assertEqual(values["pool"], "1")
        self.assertEqual(values["display"], "mica_v17" if case in DISPLAY_VALUES else "unset")
        self.assertEqual(
            values["vulkan_driver"],
            "/system_ext/lib64/gb-runtime-v1/libvulkan_freedreno.so" if private else "/fixture/unrelated-vulkan",
        )
        self.assertEqual(values["gate"], "unset")
        self.assertEqual(values["pipe_gate"], str(fd) if case == "probe64" else "unset")
        self.assertNotIn(b"fixture-opaque", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
