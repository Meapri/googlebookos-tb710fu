"""EDL bridge and launcher tests. No pyusb import or physical device access."""
import ctypes.util
import importlib.util
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from types import SimpleNamespace
from unittest import mock

INSTALL = Path(__file__).resolve().parents[1] / "scripts/install"
spec = importlib.util.spec_from_file_location("bridge", INSTALL / "edl_bridge.py")
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)


class Firehose:
    def __init__(self):
        self.cfg = SimpleNamespace(SECTOR_SIZE_IN_BYTES=4096)
        self.modules = object()
        self.calls = []
        self.ok = True
        self.hash = "ab" * 32
        self.cdc = SimpleNamespace(read=lambda length=None, timeout=-1: timeout)

    def cmd_getstorageinfo(self):
        info = dict(serial_num=123, page_size=4096, num_physical=6, mem_type="UFS", prod_name="fixture")
        return "INFO: " + json.dumps(dict(storage_info=info)), SimpleNamespace(resp=True)

    def cmd_program(self, lun, start, path, display):
        self.calls.append("program")
        return self.ok

    def xmlsend(self, xml):
        self.calls.append("digest")
        return SimpleNamespace(resp=self.ok, log=["SHA256: " + self.hash], data=b"")

    def cmd_reset(self, mode):
        self.calls.append("reset")
        return True


class BridgeTests(unittest.TestCase):
    def test_wrong_identity_blocks_read_program_and_reset(self):
        for op in ("read", "program", "reset"):
            f = Firehose()
            with self.assertRaisesRegex(RuntimeError, "wrong UFS"):
                bridge.perform(f, dict(operation=op, serial="OTHER"))
            self.assertEqual(f.calls, [])

    def test_program_requires_exact_raw_size_and_matching_device_digest(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "raw.img"
            path.write_bytes(bytes(4096))
            r = dict(operation="program", serial="123", lun=0, start_sector=1234, sectors=1,
                     path=str(path), sha256="ab" * 32)
            f = Firehose()
            self.assertEqual(bridge.perform(f, r)["sha256"], r["sha256"])
            self.assertEqual(f.calls, ["program", "digest"])
            self.assertIsNone(f.modules)
            for bad in ("short", "sparse", "digest", "nack"):
                f = Firehose()
                path.write_bytes(bytes(4096))
                if bad == "short":
                    path.write_bytes(bytes(1))
                elif bad == "sparse":
                    path.write_bytes(b"\x3a\xff\x26\xed" + bytes(4092))
                elif bad == "digest":
                    f.hash = "cd" * 32
                else:
                    f.ok = False
                with self.assertRaises(RuntimeError):
                    bridge.perform(f, r)
                self.assertNotIn("reset", f.calls)
                if bad in ("short", "sparse"):
                    self.assertEqual(f.calls, [])

    def test_initial_program_nack_is_an_error_even_if_upstream_would_return_true(self):
        f = Firehose()
        for skip in (False, True):
            with self.assertRaisesRegex(RuntimeError, "initial NACK"):
                bridge.guarded_xmlsend(lambda *_: SimpleNamespace(resp=False), f, '<program start_sector="10"/>', skip)

    def test_only_digest_gets_longer_timeout_and_restores_reader_after_error(self):
        f = Firehose()
        original = f.cdc.read
        def call(fh, xml, skip):
            self.assertEqual(fh.cdc.read(timeout=None), 120000)
            raise RuntimeError("USB error")
        with self.assertRaisesRegex(RuntimeError, "USB error"):
            bridge.guarded_xmlsend(call, f, '<getsha256digest start_sector="10"/>')
        self.assertIs(f.cdc.read, original)
        self.assertIsNone(bridge.guarded_xmlsend(lambda fh, *_: fh.cdc.read(timeout=None), f, '<nop/>'))

    def test_missing_or_ambiguous_digest_never_reports_success(self):
        f = Firehose()
        for logs in ([], ["ab" * 32, "cd" * 32]):
            f.xmlsend = lambda _: SimpleNamespace(resp=True, log=logs, data=b"")
            with self.assertRaisesRegex(RuntimeError, "ambiguous"):
                bridge.digest(f, 0, 10, 1)

    def test_storage_capacity_is_not_a_compatibility_check(self):
        for luns, blocks in ((6, 31_250_000), (6, 62_500_000), (8, 250_000_000)):
            f = Firehose()
            info = dict(serial_num=123, page_size=4096, num_physical=luns, total_blocks=blocks,
                        mem_type="UFS", prod_name="fixture")
            f.cmd_getstorageinfo = lambda: ("INFO: " + json.dumps(dict(storage_info=info)), SimpleNamespace(resp=True))
            self.assertEqual(bridge.storage_identity(f)["luns"], luns)
        for change in (dict(page_size=512), dict(mem_type="eMMC"), dict(num_physical=9), dict(serial_num=0)):
            info.update(page_size=4096, mem_type="UFS", num_physical=6, serial_num=123)
            info.update(change)
            with self.assertRaisesRegex(RuntimeError, "unsupported or unidentified"):
                bridge.storage_identity(f)


class LibusbTests(unittest.TestCase):
    """Library loading is simulated except where a test says otherwise."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.arm, self.intel = Path(temp.name, "opt/homebrew"), Path(temp.name, "usr/local")
        self.usable = set()
        self.requested = []
        self.system_backend = None
        for patch in (mock.patch.object(bridge, "HOMEBREW_PREFIXES", (str(self.arm), str(self.intel))),
                      mock.patch.object(bridge, "libusb_problem", self.problem)):
            patch.start()
            self.addCleanup(patch.stop)

    def problem(self, path):
        return None if str(path) in self.usable else "incompatible architecture"

    def get_backend(self, find_library=None):
        path = find_library("usb-1.0") if find_library else None
        self.requested.append(path)
        return path or self.system_backend

    def install(self, prefix, usable=True):
        path = prefix / "lib/libusb-1.0.dylib"
        path.parent.mkdir(parents=True)
        path.touch()
        if usable:
            self.usable.add(str(path))
        return str(path)

    def find(self, explicit=None, system="darwin", machine="arm64"):
        return bridge.find_backend(self.get_backend, explicit, system, machine)

    def test_homebrew_library_matching_python_is_found_without_environment(self):
        arm, intel = self.install(self.arm), self.install(self.intel)
        with mock.patch.dict(os.environ, clear=True):
            self.assertEqual(self.find(machine="arm64"), arm)
            self.assertEqual(self.find(machine="x86_64"), intel)

    def test_wrong_architecture_falls_through_to_the_other_prefix(self):
        self.install(self.arm, usable=False)
        intel = self.install(self.intel)
        self.assertEqual(self.find(machine="arm64"), intel)
        self.assertEqual(self.requested, [intel])

    def test_explicit_library_is_never_replaced(self):
        self.install(self.arm)
        for system in ("darwin", "linux", "win32"):
            with self.assertRaisesRegex(RuntimeError, "--libusb /custom/libusb.dylib is unusable.*architecture"):
                self.find("/custom/libusb.dylib", system)
        self.assertEqual(self.requested, [])
        custom = self.install(self.intel)
        self.assertEqual(self.find(custom), custom)
        self.assertEqual(self.requested, [custom])

    def test_relative_explicit_file_becomes_absolute_but_a_soname_is_kept(self):
        directory = Path(self.install(self.arm)).parent
        previous = os.getcwd()
        os.chdir(directory)
        try:
            expected = os.path.abspath("libusb-1.0.dylib")
            self.usable = {expected, "libusb-1.0.so.0"}
            self.assertEqual(self.find("libusb-1.0.dylib"), expected)
        finally:
            os.chdir(previous)
        self.assertEqual(self.find("libusb-1.0.so.0", "linux"), "libusb-1.0.so.0")

    def test_system_search_remains_the_fallback_and_the_only_search_elsewhere(self):
        self.system_backend = "system"
        self.assertEqual(self.find(), "system")
        self.install(self.arm)
        for system in ("linux", "win32"):
            self.assertEqual(self.find(system=system), "system")
        self.assertEqual(self.requested, [None] * 3)

    def test_failure_names_every_path_and_the_python_architecture(self):
        arm = self.install(self.arm, usable=False)
        with self.assertRaises(RuntimeError) as caught:
            self.find()
        message = str(caught.exception)
        for part in (bridge.describe_python(), "brew install libusb", f"{arm}: incompatible architecture",
                     f"{self.intel}/lib/libusb-1.0.dylib: not installed"):
            self.assertIn(part, message)
        with self.assertRaises(RuntimeError) as caught:
            self.find(system="linux")
        self.assertNotIn("brew", str(caught.exception))

    def test_real_loader_rejects_non_libraries_and_unrelated_libraries(self):
        # setUp replaced the loader on the shared module; use an unpatched copy.
        real = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(real)
        self.assertIsNotNone(real.libusb_problem(self.install(self.arm)))
        self.assertIsNotNone(real.libusb_problem("/nonexistent/libusb-1.0.dylib"))
        unrelated = ctypes.util.find_library("c")
        if unrelated:
            self.assertEqual(real.libusb_problem(unrelated), "not a libusb-1.0 library")


FAKE_CLIENT = {
    "requirements.txt": "pyusb\n",
    "usb/__init__.py": "",
    "usb/core.py": """
from pathlib import Path
def find(**query):
    assert (query["idVendor"], query["idProduct"]) == (0x05c6, 0x9008) and query["backend"] == "backend"
    return iter(range(int((Path(__file__).parents[1] / "devices").read_text())))
""",
    "usb/backend/__init__.py": "",
    "usb/backend/libusb1.py": "def get_backend(find_library=None):\n    return 'backend'\n",
    "edlclient/__init__.py": "",
    "edlclient/Library/__init__.py": "",
    "edlclient/Library/Connection/__init__.py": "",
    "edlclient/Library/Connection/usblib.py": """
from pathlib import Path
class usb_class:
    def connect(self):
        with open(Path(__file__).parents[3] / "connects", "a") as log:
            log.write("x")
        return not (Path(__file__).parents[3] / "unopenable").exists()
""",
    "edlclient/Library/firehose.py": """
import json
from types import SimpleNamespace
class firehose:
    cfg = SimpleNamespace(SECTOR_SIZE_IN_BYTES=4096)
    def xmlsend(self, data, skipresponse=False):
        raise AssertionError("no XML expected")
    def cmd_getstorageinfo(self):
        info = dict(serial_num=123, page_size=4096, num_physical=6, mem_type="UFS", prod_name="fixture")
        return "INFO: " + json.dumps(dict(storage_info=info)), SimpleNamespace(resp=True)
""",
    "edlclient/Library/firehose_client.py": """
from edlclient.Library.firehose import firehose
class firehose_client:
    firehose = firehose()
""",
    "edl.py": """
import sys
from edlclient.Library.Connection.usblib import usb_class
from edlclient.Library.firehose_client import firehose_client
assert "--devicemodel=TB710FU" in sys.argv and "--memory=ufs" in sys.argv
usb = usb_class()
while not usb.connect():
    pass
firehose_client().handle_firehose("getstorageinfo", {})
""",
}


class BridgeProcessTests(unittest.TestCase):
    """The complete bridge process, as gb-install starts it, against a fake client."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.client = self.root / "edl host"
        for name, text in FAKE_CLIENT.items():
            path = self.client / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        (self.client / "devices").write_text("1")

    def run_bridge(self, libusb=None):
        request = dict(operation="probe", client=str(self.client), loader="loader.melf", libusb=libusb, serial="")
        (self.root / "request.json").write_text(json.dumps(request))
        self.response = self.root / "response.json"
        return subprocess.run([sys.executable, "-I", str(INSTALL / "edl_bridge.py"), str(self.root / "request.json"),
                               str(self.response)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              universal_newlines=True, timeout=60)

    def assert_blocked(self, result, *parts):
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertFalse(self.response.exists())
        self.assertNotIn("Traceback", result.stderr)
        for part in ("EDL bridge blocked: ",) + parts:
            self.assertIn(part, result.stderr)

    def test_probe_reports_identity(self):
        result = self.run_bridge()
        self.assertEqual(result.returncode, 0, result.stderr)
        response = json.loads(self.response.read_text())
        self.assertTrue(response["ok"])
        self.assertEqual(response["identity"]["serial"], "123")

    def test_missing_pyusb_explains_how_to_create_an_environment(self):
        # Shadowing keeps this independent of whether the test's Python has pyusb.
        (self.client / "usb/__init__.py").write_text("raise ModuleNotFoundError(\"No module named 'usb'\", name='usb')\n")
        self.assert_blocked(self.run_bridge(), "No module named 'usb'",
                            f"Python {platform.python_version()} (", "3.10 or newer", "-m venv",
                            str(self.client / "requirements.txt"), "--python", "pip install --user")

    def test_import_fallback_does_not_hide_the_missing_module(self):
        (self.client / "edlclient/Library/firehose.py").write_text(
            "try:\n    import missing_dependency_x\nexcept ImportError:\n    import Library_y\n")
        result = self.run_bridge()
        self.assert_blocked(result, "No module named 'missing_dependency_x'")
        self.assertNotIn("Library_y", result.stderr)

    def test_requires_exactly_one_device_before_connecting(self):
        for count in ("0", "2"):
            (self.client / "devices").write_text(count)
            self.assert_blocked(self.run_bridge(), "exactly one EDL/9008 device; no loader uploaded", f"({count} found)")
        self.assertFalse((self.client / "connects").exists())

    def test_visible_but_unopenable_device_fails_instead_of_retrying_forever(self):
        (self.client / "unopenable").touch()
        self.assert_blocked(self.run_bridge(), "cannot be opened; no loader uploaded")
        self.assertEqual(len((self.client / "connects").read_text()), bridge.MAX_CONNECT_FAILURES)

    def test_unusable_explicit_library_stops_before_usb(self):
        self.assert_blocked(self.run_bridge("/nonexistent/libusb.dylib"), "--libusb /nonexistent/libusb.dylib")
        self.assertFalse((self.client / "connects").exists())


@unittest.skipIf(os.name == "nt", "POSIX launcher")
class LauncherTests(unittest.TestCase):
    ECHO = '#!/bin/sh\necho "$0" "$$"\nfor a in "$@"; do echo "[$a]"; done\n'

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.base = Path(temp.name).resolve()
        self.repo = self.base / "source tree"
        self.scripts = self.repo / "scripts/install"
        self.scripts.mkdir(parents=True)
        shutil.copy(INSTALL / "install.sh", self.scripts)
        (self.repo / "crates").mkdir()
        self.sources = [self.repo / "Cargo.toml", self.repo / "Cargo.lock", self.repo / "crates/lib.rs",
                        self.scripts / "edl_bridge.py"]
        for path in self.sources:
            path.touch()
            os.utime(path, (1000, 1000))
        # Only these commands exist, so an installed cargo cannot affect results.
        self.bin = self.base / "bin"
        self.bin.mkdir()
        for tool in ("dirname", "find"):
            (self.bin / tool).symlink_to(shutil.which(tool))
        self.awake = self.base / "awake"
        self.executable(self.bin / "caffeinate", f'#!/bin/sh\necho "$@" > "{self.awake}.new"\nmv "{self.awake}.new" "{self.awake}"\n')
        (self.bin / "mv").symlink_to(shutil.which("mv"))
        self.system("Linux")

    def executable(self, path, text=ECHO, mode=0o755):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        path.chmod(mode)
        return path

    def system(self, name):
        self.executable(self.bin / "uname", f"#!/bin/sh\necho {name}\n")

    def launch(self, *args, **env):
        env = dict(dict(PATH=str(self.bin), HOME=str(self.base / "home"), HOMEBREW_PREFIX=str(self.base / "brew")), **env)
        return subprocess.run(["/bin/sh", str(self.scripts / "install.sh"), *args], env=env, cwd=str(self.base),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=60)

    def assert_ran(self, result, program, *args):
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = result.stdout.splitlines()
        self.assertEqual(lines[0].rsplit(" ", 1)[0], str(program))
        self.assertEqual(lines[1:], [f"[{a}]" for a in args])
        return lines[0].rsplit(" ", 1)[1]

    def cargo_args(self, *args):
        return ("run", "--release", "--locked", "--manifest-path", str(self.repo / "Cargo.toml"),
                "-p", "gb-installer", "--") + args

    def test_bundled_binary_is_preferred_and_arguments_are_preserved(self):
        self.executable(self.bin / "cargo")
        bundled = self.executable(self.scripts / "gb-install")
        self.assert_ran(self.launch("probe", "--loader", "a b", ""), bundled, "probe", "--loader", "a b", "")

    def test_bundled_binary_without_execute_permission_is_reported(self):
        self.executable(self.scripts / "gb-install", mode=0o644)
        cargo = self.executable(self.bin / "cargo")
        result = self.launch("probe")
        self.assert_ran(result, cargo, *self.cargo_args("probe"))
        self.assertIn("chmod +x", result.stderr)

    def test_cargo_on_path_wins_then_rustup_locations(self):
        homebrew = self.executable(self.base / "brew/opt/rustup/bin/cargo")
        self.assert_ran(self.launch("probe"), homebrew, *self.cargo_args("probe"))
        home = self.executable(self.base / "home/.cargo/bin/cargo")
        self.assert_ran(self.launch("probe"), home, *self.cargo_args("probe"))
        custom = self.executable(self.base / "custom/bin/cargo")
        self.assert_ran(self.launch("probe", CARGO_HOME=str(self.base / "custom")), custom, *self.cargo_args("probe"))
        path = self.executable(self.bin / "cargo")
        self.assert_ran(self.launch("probe"), path, *self.cargo_args("probe"))

    def test_release_build_runs_without_cargo_only_while_current(self):
        for built, env in ((self.repo / "target/release/gb-install", {}),
                           (self.base / "elsewhere/release/gb-install", dict(CARGO_TARGET_DIR=str(self.base / "elsewhere")))):
            self.executable(built)
            os.utime(built, (2000, 2000))
            self.assert_ran(self.launch("probe", **env), built, "probe")
            for source in self.sources:
                os.utime(source, (3000, 3000))
                result = self.launch("probe", **env)
                self.assertEqual((result.returncode, result.stdout), (1, ""), source)
                self.assertIn("older than the installer source", result.stderr)
                os.utime(source, (1000, 1000))

    def test_missing_cargo_is_explained(self):
        for env in ({}, dict(HOME="")):
            result = self.launch("probe", **env)
            self.assertEqual((result.returncode, result.stdout), (1, ""))
            self.assertIn("https://rustup.rs", result.stderr)

    def test_only_a_mac_flash_execution_prevents_idle_sleep(self):
        bundled = self.executable(self.scripts / "gb-install")
        for system, args in (("Linux", ("flash", "--execute")), ("Darwin", ("flash",)), ("Darwin", ("probe",)), ("Darwin", ())):
            self.system(system)
            self.assert_ran(self.launch(*args), bundled, *args)
        time.sleep(0.3)
        self.assertFalse(self.awake.exists())
        pid = self.assert_ran(self.launch("flash", "--work", "w", "--execute"), bundled, "flash", "--work", "w", "--execute")
        deadline = time.monotonic() + 10
        while not self.awake.exists() and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertEqual(self.awake.read_text().split(), ["-i", "-w", pid])


if __name__ == "__main__":
    unittest.main()
