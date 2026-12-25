"""Offline TB710FU stock restore and ADB triage. Never touches a USB device."""
import hashlib
import json
import os
from pathlib import Path
import pty
import runpy
import shlex
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib


ROOT = Path(__file__).resolve().parents[1]
RESTORE = ROOT / "scripts/edl-restore-backup.sh"
DIAGNOSE = ROOT / "scripts/diagnose-boot-failure.sh"
BRIDGE = ROOT / "scripts/install/edl_bridge.py"
PIN = "87f8f12681b556258a5c30df95595d4b9fa624e34f0181f25840fdb80b208dc5"
COMMIT = "2f8e89a848afaaef68997fcbcb5b178d958d497b"
OS = ["super", "boot_a", "init_boot_a", "vendor_boot_a", "dtbo_a", "recovery_a", "vbmeta_system_a", "vbmeta_a"]
CALIBRATION = ["persist", "fsg", "modemst1", "modemst2", "fsc"]
EXTRA = ["userdata", "boot_b", "xbl_a"]
SECTOR = 4096


def executable(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    path.chmod(0o755)


class Sandbox(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="tb710fu fixture ")
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name).resolve()
        self.repo = self.base / "test source"
        self.scripts = self.repo / "scripts"
        self.scripts.mkdir(parents=True)
        self.bin = self.base / "bin"
        self.bin.mkdir()
        (self.bin / "python3").symlink_to(sys.executable)
        self.env = dict(os.environ, GB_HOST_DIR=str(self.base), PATH=f"{self.bin}:{os.environ['PATH']}",
                        FIXTURE=str(self.base), ADB=str(self.bin / "adb"))

    def invoke(self, script, *args, typed=None, piped=None, code=0):
        master, slave = pty.openpty()
        try:
            if typed is not None:
                os.write(master, (typed + "\n\x04").encode())
            result = subprocess.run([str(script), *map(str, args)], env=self.env, cwd=self.base,
                                    stdin=slave if typed is not None else None, input=piped,
                                    capture_output=True, text=True, timeout=60)
        finally:
            os.close(master)
            os.close(slave)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        return result.stdout + result.stderr


def gpt(names, active=True, overlap=False):
    """A tiny real GPT with CRCs and a backup copy, plus untouched sentinel sectors."""
    disk = bytearray(b"!" * (64 * SECTOR))
    entries = bytearray(SECTOR)
    for index, name in enumerate(names):
        sector = 4 + index * 2
        if overlap and index == 1:
            sector = 4
        flags = int(name == ("boot_a" if active else "boot_b")) << 50
        struct.pack_into("<16s16sQQQ72s", entries, 128 * index, b"type", bytes([index + 1]),
                         sector, sector + int(name == "super"), flags, name.encode("utf-16le"))
    for here, other, table in [(1, 63, 2), (63, 1, 62)]:
        pos = here * SECTOR
        struct.pack_into("<8sIIIIQQQQ16sQIII", disk, pos, b"EFI PART", 0x10000, 92, 0, 0, here,
                         other, 3, 61, b"disk", table, 32, 128, zlib.crc32(entries))
        struct.pack_into("<I", disk, pos + 16, zlib.crc32(disk[pos:pos + 92]))
        disk[table * SECTOR:(table + 1) * SECTOR] = entries
    return disk


# Use the installer's existing fake PyUSB/client and its real bridge process.
# Only Firehose is extended here, with two tiny local files acting as UFS LUNs.
FIREHOSE = r'''
from pathlib import Path
from types import SimpleNamespace
from xml.etree import ElementTree
import hashlib, json, os

base = Path(os.environ["FIXTURE"])
trace = base / "events"

def log(message):
    with trace.open("a") as out:
        out.write(message + "\n")

class firehose:
    cfg = SimpleNamespace(SECTOR_SIZE_IN_BYTES=4096)
    cdc = SimpleNamespace(read=lambda length=None, timeout=None: b"")
    def cmd_getstorageinfo(self):
        serial = "UFS123"
        if (base / "swap").exists() and trace.exists() and "program " in trace.read_text():
            serial = "OTHER"
        info = dict(serial_num=serial, page_size=4096, num_physical=2, mem_type="UFS", prod_name="fixture")
        log("identity " + serial)
        return "INFO: " + json.dumps(dict(storage_info=info)), SimpleNamespace(resp=True)
    def cmd_read(self, lun, start, sectors, path, display):
        log(f"read {lun} {start} {sectors}")
        disk = (base / str(lun)).read_bytes()
        Path(path).write_bytes(disk[start*4096:(start+sectors)*4096])
        return True
    def cmd_program(self, lun, start, path, display):
        assert self.modules is None
        image = Path(path)
        assert image.parent != base / "stock backup"
        log(f"program {image.stem} {lun} {start}")
        with (base / str(lun)).open("r+b") as disk:
            disk.seek(start * 4096)
            disk.write(image.read_bytes())
        return True
    def xmlsend(self, data, skipresponse=False):
        elem = ElementTree.fromstring(data).find("getsha256digest")
        lun, start, sectors = [int(elem.attrib[k]) for k in
                               ("physical_partition_number", "start_sector", "num_partition_sectors")]
        log(f"digest {lun} {start} {sectors}")
        disk = (base / str(lun)).read_bytes()
        digest = hashlib.sha256(disk[start*4096:(start+sectors)*4096]).hexdigest()
        if (base / "no-digest").exists() or ((base / "bad-digest").exists() and "program " in trace.read_text()):
            digest = "0" * 64
        return SimpleNamespace(resp=True, log=["SHA256: " + digest], data=b"")
    def cmd_reset(self, mode):
        log("reset")
        return False
'''


class RestoreTests(Sandbox):
    def setUp(self):
        super().setUp()
        self.script = Path(shutil.copy(RESTORE, self.scripts))
        self.backup = self.base / "stock backup"
        self.backup.mkdir()
        self.loader = self.base / "stock/xbl_s_devprg_ns.melf"
        self.loader.parent.mkdir()
        self.loader.write_bytes(b"offline fixture programmer")
        pins = (ROOT / "crates/gb-installer/src/edl.rs").read_text()
        self.assertIn(PIN, pins)
        self.assertIn(COMMIT, pins)
        # Only our throwaway source tree trusts the fixture. There is no
        # production flag or environment variable to override a loader pin.
        fixture = self.repo / "crates/gb-installer/src/edl.rs"
        fixture.parent.mkdir(parents=True)
        fixture.write_text(pins.replace(PIN, hashlib.sha256(self.loader.read_bytes()).hexdigest()))
        (self.scripts / "install").mkdir()
        bridge = BRIDGE.read_text()
        interpreter = sys.executable
        if sys.version_info < (3, 10) and shutil.which("python3.12"):
            interpreter = shutil.which("python3.12")
        elif sys.version_info < (3, 10):
            # Apple's 3.9 can run the fake client but not the production client.
            bridge = bridge.replace("MIN_CLIENT_PYTHON = (3, 10)", "MIN_CLIENT_PYTHON = (3, 9)")
        (self.scripts / "install/edl_bridge.py").write_text(bridge)
        self.client = self.base / "edl-host"
        fake = runpy.run_path(str(ROOT / "tests/test_edl_installer_bridge.py"))["FAKE_CLIENT"]
        for name, text in {**fake, "edlclient/Library/firehose.py": FIREHOSE, "devices": "1"}.items():
            target = self.client / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text)
        self.python = self.base / "edl-python/bin/python"
        self.python.parent.mkdir(parents=True)
        self.python.symlink_to(interpreter)
        executable(self.bin / "git", f'''#!/bin/sh
case "$*" in
    *"rev-parse HEAD") echo {COMMIT} ;;
    *"status --porcelain") if [ -f "$FIXTURE/dirty" ]; then echo modified; fi ;;
    *) exit 1 ;;
esac
''')
        executable(self.bin / "uname", "#!/bin/sh\necho Darwin\n")
        executable(self.bin / "caffeinate", '#!/bin/sh\necho "$@" > "$FIXTURE/awake"\n')
        self.luns = [["super", *CALIBRATION, "userdata"], [*OS[1:], "boot_b", "xbl_a"]]
        for lun, names in enumerate(self.luns):
            (self.base / str(lun)).write_bytes(gpt(names))
        for name in OS + CALIBRATION + EXTRA:
            self.image(name).write_bytes(name.encode().ljust(SECTOR * (2 if name == "super" else 1), b"\0"))
        self.manifest = self.backup / "SHA256SUMS"
        self.checksums()

    def image(self, name):
        return self.backup / (name + (".bin" if name == "super" else ".img"))

    def checksums(self):
        self.manifest.write_text("".join(f"{hashlib.sha256(p.read_bytes()).hexdigest()}  ./{p.name}\n"
                                         for p in self.backup.iterdir() if p != self.manifest))

    def restore(self, *args, **kwargs):
        return self.invoke(self.script, "--backup", self.backup, *args, **kwargs)

    def events(self, key):
        path = self.base / "events"
        return [line for line in path.read_text().splitlines() if line.startswith(key)] if path.exists() else []

    def test_default_is_offline_and_prints_exact_command(self):
        (self.backup / ".DS_Store").touch()
        report = self.restore("--serial", "UFS123")
        self.assertIn("DRY-RUN", report)
        self.assertIn("SHA256SUMS OK: 16", report)
        self.assertIn("SKIP protected partitions: persist", report)
        self.assertEqual([line.split()[1] for line in report.splitlines() if line.startswith("  program ")], OS)
        self.assertEqual(shlex.split(report.splitlines()[-1]),
                         [str(self.script), "--backup", str(self.backup), "--loader", str(self.loader),
                          "--edl-client", str(self.client), "--python", str(self.python), "--serial", "UFS123", "--execute"])
        self.assertFalse((self.base / "awake").exists())
        self.assertFalse((self.client / "connects").exists())

    def test_tampering_including_unselected_images_stops_before_usb(self):
        for name in ("super", "boot_a", "persist", "userdata"):
            with self.subTest(name=name):
                image = self.image(name)
                original = image.read_bytes()
                image.write_bytes(b"changed")
                self.assertIn("SHA-256 mismatch", self.restore("--execute", typed="RESTORE YES", code=1))
                image.write_bytes(original)
        self.assertEqual(self.events(""), [])

    def test_loader_and_host_tool_refusals(self):
        original = self.loader.read_bytes()
        self.loader.write_bytes(b"unqualified programmer")
        self.assertIn("SHA-256 mismatch: xbl_s_devprg_ns.melf", self.restore(code=1))
        self.loader.write_bytes(original)
        self.assertIn("edl-python executable missing", self.restore("--python", "/nonexistent/python", code=1))
        self.assertIn("unusable", self.restore("--libusb", "/missing/libusb.dylib", code=1))
        (self.base / "dirty").touch()
        self.assertIn("modifications", self.restore(code=1))
        self.assertFalse((self.client / "connects").exists())

    def test_manifest_paths_coverage_duplicates_and_symlinks(self):
        original = self.manifest.read_text()
        for extra in ["0" * 64 + "  ../super.bin\n", original.splitlines()[0] + "\n"]:
            self.manifest.write_text(original + extra)
            self.assertIn("SHA256SUMS", self.restore(code=1))
        self.manifest.write_text(original)
        image = self.image("persist")
        image.unlink()
        image.symlink_to(self.image("boot_a"))
        self.assertIn("non-symlink", self.restore(code=1))
        (self.backup / "modem.img").write_bytes(b"missing")
        self.assertIn("missing from SHA256SUMS", self.restore(code=1))

    def test_missing_required_partition_and_sparse_or_short_dumps(self):
        image = self.image("vbmeta_a")
        for blob, hint in [(b"\x3a\xff\x26\xed" + bytes(4092), "sparse"), (b"x", "aligned"), (None, "required")]:
            if blob is None:
                image.unlink()
            else:
                image.write_bytes(blob)
            self.checksums()
            self.assertIn(hint, self.restore(code=1))
        self.assertEqual(self.events(""), [])

    def test_unattended_or_incorrect_confirmation_cannot_write(self):
        self.assertIn("interactive terminal", self.restore("--execute", piped="RESTORE YES\n", code=1))
        self.assertIn("cancelled", self.restore("--serial", "UFS123", "--execute", typed="RESTORE YES", code=1))
        self.assertIn("wrong UFS", self.restore("--serial", "OTHER", "--execute", typed="RESTORE OTHER", code=1))
        self.assertEqual(self.events("program"), [])

    def test_execute_only_writes_verified_targets_and_never_resets(self):
        report = self.restore("--execute", "--serial", "UFS123", typed="RESTORE UFS123")
        self.assertIn("Wipe data/factory reset", report)
        self.assertEqual([line.split()[1] for line in self.events("program")], OS)
        self.assertEqual(self.events("digest")[0], "digest 0 1 1")
        self.assertEqual(len(self.events("digest")), len(OS) + 1)
        self.assertEqual(self.events("reset"), [])
        self.assertRegex((self.base / "awake").read_text(), r"^-i -w [0-9]+")
        for lun, names in enumerate(self.luns):
            expected = gpt(names)
            for i, name in enumerate(names):
                if name in OS:
                    pos = (4 + i * 2) * SECTOR
                    blob = self.image(name).read_bytes()
                    expected[pos:pos + len(blob)] = blob
            self.assertEqual((self.base / str(lun)).read_bytes(), expected)

    def test_stock_backup_manifest_binds_checksums_and_ufs_even_without_cli_serial(self):
        metadata = self.backup / "backup-manifest.json"
        hashes = {p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                  for p in self.backup.iterdir() if p != self.manifest}
        record = dict(schema=1, slot="a", hashes=hashes, client=COMMIT,
                      loader_sha256=hashlib.sha256(self.loader.read_bytes()).hexdigest(),
                      identity=dict(memory="ufs", sector_bytes=4096, luns=2, product="fixture", serial="ORIGINAL"))
        metadata.write_text(json.dumps(record))
        self.assertIn("--serial ORIGINAL --execute", self.restore("--plan"))
        self.assertIn("differs from backup", self.restore("--serial", "UFS123", code=1))
        self.assertIn("wrong UFS serial", self.restore("--execute", typed="RESTORE ORIGINAL", code=1))
        self.assertEqual(self.events("read"), [])
        hashes["persist.img"] = "0" * 64
        metadata.write_text(json.dumps(record))
        self.assertIn("disagrees with SHA256SUMS", self.restore(code=1))
        self.assertEqual(self.events("program"), [])

    def test_optional_partitions_absent_or_ambiguous(self):
        self.image("dtbo_a").unlink()
        self.image("recovery_a").unlink()
        self.image("boot_a").rename(self.backup / "boot_a")
        self.checksums()
        report = self.invoke(self.script, self.backup)
        self.assertNotIn("program dtbo_a", report)
        self.assertNotIn("program recovery_a", report)
        self.assertIn("program boot_a <- boot_a ", report)
        self.image("boot_a").write_bytes(bytes(SECTOR))
        self.checksums()
        self.assertIn("ambiguous backup", self.restore(code=1))

    def test_calibration_needs_flag_and_second_confirmation_before_any_write(self):
        args = ["--execute", "--allow-persist-restore"]
        self.assertIn("DANGER", self.restore(*args, typed="RESTORE YES\nwrong", code=1))
        self.assertEqual(self.events("program"), [])
        self.restore(*args, typed="RESTORE YES\nRESTORE PERSIST UFS123")
        self.assertEqual([line.split()[1] for line in self.events("program")], OS + CALIBRATION)

    def test_invalid_gpt_or_wrong_image_size_stops_the_entire_plan(self):
        bad_crc = gpt(self.luns[1])
        bad_crc[-SECTOR + 16] ^= 1
        for disk, error in [(bad_crc, "CRC"), (gpt(self.luns[1], active=False), "slot A"),
                            (gpt(self.luns[1], overlap=True), "overlapping GPT")]:
            (self.base / "1").write_bytes(disk)
            self.assertIn(error, self.restore("--execute", typed="RESTORE YES", code=1))
        (self.base / "1").write_bytes(gpt(self.luns[1]))
        self.image("vbmeta_a").write_bytes(bytes(2 * SECTOR))
        self.checksums()
        self.assertIn("image size differs", self.restore("--execute", typed="RESTORE YES", code=1))
        self.assertEqual(self.events("program"), [])

    def test_digest_failure_or_device_swap_stops_without_retry_or_reset(self):
        for marker, error in [("bad-digest", "device SHA-256 mismatch"), ("swap", "wrong UFS storage serial")]:
            (self.base / marker).touch()
            self.assertIn(error, self.restore("--execute", typed="RESTORE YES", code=1))
            self.assertEqual(self.events("program"), ["program super 0 4"])
            self.assertEqual(self.events("reset"), [])
            (self.base / marker).unlink()
            (self.base / "events").unlink()

    def test_unusable_device_digest_blocks_before_programming(self):
        (self.base / "no-digest").touch()
        self.assertIn("GPT digest preflight", self.restore("--execute", typed="RESTORE YES", code=1))
        self.assertEqual(self.events("program"), [])

    def test_firmware_backed_up_alongside_super_must_match_and_is_never_written(self):
        (self.base / "1").write_bytes(gpt([*self.luns[1], "pvmfw_a"]))
        self.image("pvmfw_a").write_bytes(b"?" * SECTOR)
        self.checksums()
        self.assertIn("preserved pvmfw_a", self.restore("--execute", typed="RESTORE YES", code=1))
        self.assertEqual(self.events("program"), [])
        self.image("pvmfw_a").write_bytes(b"!" * SECTOR)
        self.checksums()
        self.restore("--execute", typed="RESTORE YES")
        self.assertEqual([line.split()[1] for line in self.events("program")], OS)


CURRENT = "shell am get-current-user"
MAIN = "shell cmd user get-main-user"
PSTORE = "shell cat /sys/fs/pstore/console-* /sys/fs/pstore/dmesg-*"
LAST = "shell cat /proc/last_kmsg"
LOGCAT = "logcat -b all -d -t 6000"
CRASH = "logcat -b crash -d -t 1000"
DMESG = "shell dmesg"
COMPLETE = "shell getprop sys.boot_completed"
ANIM = "shell getprop init.svc.bootanim"
REASON = "shell getprop ro.boot.bootreason"
VENDOR = "shell getprop ro.product.vendor.device"
HEALTHY = {
    "get-state": "device", VENDOR: "TB710FU", "shell getprop ro.vendor.build.fingerprint": "",
    CURRENT: "11", MAIN: "11", "shell getprop ro.fw.mu.headless_system_user": "true",
    COMPLETE: "1", ANIM: "stopped", "shell getprop init.svc.surfaceflinger": "running",
    REASON: "reboot", "shell getprop sys.boot.reason": "reboot", "shell cat /proc/uptime": "250.20 500.0",
    "shell pidof com.android.systemui": "123", "shell dumpsys -t 3 SurfaceFlinger --latency": "16666666",
    "shell ls /sys/fs/pstore": "", PSTORE: ("", "No such file or directory", 1),
    LAST: ("", "Permission denied", 1), CRASH: "", LOGCAT: "boot completed",
    DMESG: "watchdog: initialized. Gunyah hypervisor ready",
}


class TriageTests(Sandbox):
    def setUp(self):
        super().setUp()
        self.script = Path(shutil.copy(DIAGNOSE, self.scripts))

    def triage(self, changes, *args, code=2):
        # Every ADB invocation must target the selected serial. Unexpected
        # commands (including any accidental device mutation) fail the test.
        (self.base / "queried").unlink(missing_ok=True)
        stub = r'''#!/bin/sh
set -eu
if [ "$1" != -s ] || [ "$2" != ADB123 ]; then exit 96; fi
shift 2
echo "$*" >> "$FIXTURE/calls"
case "$*" in
    'shell am switch-user '*)
        echo "$4" > "$FIXTURE/switched"
        echo "Switch requested"
        exit 0 ;;
    'shell am get-current-user')
        if [ -f "$FIXTURE/switched" ]; then cat "$FIXTURE/switched"; exit 0; fi
        if [ -f "$FIXTURE/race" ] && [ -f "$FIXTURE/queried" ]; then echo 12; exit 0; fi
        touch "$FIXTURE/queried" ;;
esac
case "$*" in
'''
        for command, value in {**HEALTHY, **changes}.items():
            out, err, rc = (value, "", 0) if isinstance(value, str) else value
            stub += (f"  {shlex.quote(command)}) printf '%s\\n' {shlex.quote(out)}; "
                     f"printf '%s' {shlex.quote(err)} >&2; exit {rc} ;;\n")
        stub += '  *) echo "$*" > "$FIXTURE/unexpected"; exit 97 ;;\nesac\n'
        executable(self.bin / "adb", stub)
        report = self.invoke(self.script, "-s", "ADB123", *args, code=code)
        self.bundle = sorted((self.repo / "artifacts/boot-triage").iterdir())[-1]
        self.assertRegex(self.bundle.name, r"^\d{8}T\d{6}\.\d{6}Z$")
        self.assertEqual(self.bundle.stat().st_mode & 0o077, 0)
        self.assertIn(str(self.bundle), report)
        self.assertIn("부팅 진단", report)
        self.assertTrue((self.bundle / "summary.txt").is_file())
        self.assertFalse((self.base / "unexpected").exists())
        if "--fix-user" not in args:
            self.assertFalse((self.base / "switched").exists())
        return report

    def test_healthy_boot_and_missing_privileged_logs(self):
        report = self.triage({LOGCAT: "BT ADB123 AA:bb:CC:dd:EE:ff\navc: denied { read } input",
                              DMESG: ("", "Operation not permitted", 1)}, code=0)
        self.assertIn("HEALTHY", report)
        self.assertIn("Limited evidence", report)
        self.assertNotIn("SELINUX_AVC_FLOOD", report)
        self.assertIn("dmesg\tdenied", (self.bundle / "status.tsv").read_text())
        self.assertIn("<serial> <MAC>", (self.bundle / "raw/logcat.txt").read_text())
        self.assertLess(len(report.splitlines()), 10)

    def test_headless_is_read_only_and_prints_exact_switch(self):
        report = self.triage({CURRENT: "0\r"})
        self.assertIn("HEADLESS_SYSTEM_USER", report)
        self.assertIn(f"{shlex.quote(str(self.bin / 'adb'))} -s ADB123 shell am switch-user 11", report)
        self.assertNotIn("switch-user", (self.base / "calls").read_text())
        self.assertNotIn("ADB123", (self.bundle / "summary.txt").read_text())

    def test_explicit_fix_only_switches_to_existing_main_and_verifies(self):
        report = self.triage({CURRENT: "0"}, "--fix-user")
        self.assertIn("foreground switch verified", report)
        self.assertEqual((self.base / "switched").read_text().strip(), "11")
        calls = (self.base / "calls").read_text().splitlines()
        self.assertEqual(calls.count("shell am switch-user 11"), 1)
        self.assertEqual(calls.count(CURRENT), 3)

    def test_refuse_invalid_id_wrong_target_or_user_change_during_capture(self):
        self.triage({CURRENT: "0", MAIN: "11; reboot"}, "--fix-user")
        self.triage({CURRENT: "0", VENDOR: "OTHER"}, "--fix-user", code=1)
        self.triage({CURRENT: "0", VENDOR: ""}, "--fix-user")
        (self.base / "race").touch()
        report = self.triage({CURRENT: "0"}, "--fix-user")
        self.assertIn("skipped", report)
        self.assertFalse((self.base / "switched").exists())

    def test_avc_flood_is_classified_once_even_if_mirrored(self):
        flood = "\n".join(f"audit({i}): avc: denied {{ open }} comm={topic}"
                          for i, topic in enumerate(["boot", "input", "bluetooth", "gunyah"] * 4))
        report = self.triage({DMESG: flood, LOGCAT: flood})
        self.assertIn("SELINUX_AVC_FLOOD", report)
        self.assertIn("16 avc: denied", report)
        self.assertIn("boot=4 input=4 bluetooth=4 gunyah=4", report)
        self.assertNotIn("VM_FATAL", report)

    def test_surfaceflinger_hwc_and_multiline_systemui_crashes(self):
        report = self.triage({CRASH: "Fatal signal 6 in surfaceflinger\nFATAL EXCEPTION: main\n"
                                     "AndroidRuntime: Process: com.android.systemui, PID: 52",
                              LOGCAT: "HWC service died, restarting"})
        for name in ["DISPLAY", "SurfaceFlinger", "HWC", "SystemUI"]:
            self.assertIn(name, report)
        self.assertIn("Fatal signal 6", (self.bundle / "evidence.txt").read_text())

    def test_bootanim_hang_is_distinct_from_early_boot(self):
        changes = {COMPLETE: "0", ANIM: "running"}
        self.assertIn("bootanim (service)", self.triage(changes))
        report = self.triage({**changes, "shell cat /proc/uptime": "12.00 5.0"})
        self.assertIn("BOOT_INCOMPLETE", report)
        self.assertNotIn("DISPLAY", report)

    def test_previous_kernel_panic_watchdog_and_partial_pstore(self):
        report = self.triage({PSTORE: ("Kernel panic - not syncing: fatal exception", "No such file", 1),
                              REASON: "watchdog", LAST: "watchdog: hard LOCKUP on cpu 3"})
        self.assertIn("KERNEL_PANIC/WATCHDOG", report)
        self.assertIn("bootreason, pstore, last_kmsg", report)
        self.assertNotIn("HEALTHY", report)

    def test_vm_failures_from_crash_and_kernel_logs(self):
        report = self.triage({CRASH: "crosvm: fatal error starting VM\nCmdline: /system/bin/virglrenderer",
                              DMESG: "gunyah: failed to start VM"})
        for name in ["VM_FATAL", "crosvm", "virglrenderer", "Gunyah"]:
            self.assertIn(name, report)

    def test_unauthorized_device_does_not_trigger_more_probes(self):
        report = self.triage({"get-state": ("", "unauthorized", 1)}, "--fix-user", code=1)
        self.assertIn("USB authorization", report)
        self.assertEqual((self.base / "calls").read_text().splitlines(), ["get-state"])


if __name__ == "__main__":
    unittest.main()
