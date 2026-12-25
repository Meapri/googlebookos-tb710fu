"""Offline EDL recovery tests. Never import a real USB client or connect a tablet."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import pty
import struct
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest import mock
import xml.etree.ElementTree as ET
import zlib

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
BACKUP = SCRIPTS / "edl-backup-stock.sh"
UPGRADE = SCRIPTS / "edl-upgrade-stock-059.sh"
B = 4096


def digest(data):
    return hashlib.sha256(data).hexdigest()


def module(name):
    # Load the exact Python that the launchers assemble. All test doubles and
    # small image pins live here, never in a production flag or environment.
    code = subprocess.check_output(
        ["bash", "-c", 'source "$1"; stock_common; "$2"', "test", str(UPGRADE), "stock_" + name],
        text=True)
    scope = {"__name__": name}
    with mock.patch.object(sys, "argv", ["-", str(SCRIPTS), "."]), mock.patch.object(sys, "path", sys.path[:]):
        exec(compile(code, str(UPGRADE if name == "upgrade" else BACKUP), "exec"), scope)
    return scope


def cli(script, *args, stdin=""):
    return subprocess.run([str(script), "--python", sys.executable, *map(str, args)],
                          input=stdin, text=True, capture_output=True, timeout=15)


class StockTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="stock test ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.up = module("upgrade")

    def test_no_overwrite_even_empty_directory_or_broken_symlink(self):
        link = self.root / "dangling"
        link.symlink_to(self.root / "missing")
        for path in (link, self.root):
            result = cli(BACKUP, "--out", path, "--execute")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("already exists", result.stderr)
        self.assertEqual(list(self.root.iterdir()), [link])

    def test_checksum_failure_is_fatal_even_in_preview(self):
        bad = self.root / "wrong"
        bad.write_bytes(b"wrong firmware")
        for script, args, message in (
            (BACKUP, ["--out", self.root / "new", "--loader", bad], "loader SHA-256 mismatch"),
            (UPGRADE, ["--firmware", bad], "archive SHA-256 mismatch"),
        ):
            result = cli(script, *args)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(message, result.stderr)
        self.assertFalse((self.root / "new").exists())

    def test_execute_requires_backup_and_terminal_no_abbreviations(self):
        for args, error in ((["--execute"], "--backup"), (["--execute", "--backup", self.root], "terminal"),
                            (["--exe"], "unrecognized"), (["--execute", "--dry-run"], "not allowed")):
            result = cli(UPGRADE, *args, stdin="UPGRADE 059\n")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)

    def test_exact_confirmation(self):
        for text in ("UPGRADE 059 ", "upgrade 059", "UPGRADE 059"):
            master, slave = pty.openpty()
            try:
                os.write(master, (text + "\n").encode())
                with contextlib.redirect_stdout(io.StringIO()):
                    if text == "UPGRADE 059":
                        self.up["confirm"](slave)
                    else:
                        with self.assertRaisesRegex(RuntimeError, "confirmation"):
                            self.up["confirm"](slave)
            finally:
                os.close(master)
                os.close(slave)

    def test_all_xml_in_extracted_directory_checked_before_use(self):
        nested = self.root / "image" / "subdir"
        nested.mkdir(parents=True)
        for label in ("persist", "modemst1", "modemst2", "fsg", "fsc", "modem_a", "userdata", "metadata"):
            xml = nested / "rawprogram_extra.XML"
            xml.write_text(f'<data><program label="{label}" filename="{label}.img"/></data>')
            result = cli(UPGRADE, "--firmware", self.root)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("prohibited write " + label, result.stderr)
        xml.unlink()
        (nested / "patch5.xml").write_text('<patches><patch filename="DISK" start_sector="32"/></patches>')
        self.assertIn("forbidden patch", cli(UPGRADE, "--firmware", self.root).stderr)

    def test_exact_write_only_no_relabelled_protected_range_or_commands(self):
        audit = self.up["audit_xml"]
        program = (b'<data><program label="boot_a" filename="boot.img" physical_partition_number="4" '
                   b'start_sector="112006" num_partition_sectors="24576" SECTOR_SIZE_IN_BYTES="4096"/></data>')
        audit("rawprogram4.xml", program)
        audit("rawprogram0.xml", b'<data><program label="persist" filename=""/></data>')
        for xml in (program.replace(b'="4"', b'="0"').replace(b'112006', b'904'),
                    program.replace(b"24576", b"24577"), program.replace(b"112006", b"NUM_DISK_SECTORS-1."),
                    program.replace(b"boot.img", b"../boot.img"), program.replace(b"<program ", b'<program sparse="true" '),
                    b'<data><erase label="persist"/></data>', b'<data><patch filename="DISK"/></data>',
                    b'<data><foo><program filename="persist.img"/></foo></data>',
                    b'<!DOCTYPE data [<!ENTITY x "evil">]><data/>'):
            with self.subTest(xml=xml), self.assertRaises(RuntimeError):
                audit("rawprogram.xml", xml)

    def test_actual_059_ranges_and_protection(self):
        plan = self.up["ranges"]()
        self.assertEqual(len(plan), 16)
        self.assertEqual(plan["super_1.img"], (0, 9608, 99))
        self.assertEqual(plan["super_4.img"], (0, 803464, 1887691))
        self.assertEqual(plan["pvmfw.img"], (4, 342166, 256))
        self.assertEqual(plan["vbmeta_system.img"], (0, 4990344, 1))
        self.assertEqual(sum(n*B for _, _, n in plan.values()), 13972189184)
        self.assertEqual(set(l for l, _, _ in plan.values()), {0, 4})
        self.assertEqual(set(row[0] for row in self.up["PAYLOAD"].values()),
                         set(self.up["RECOVERY"]) - {"persist"})
        self.up["PAYLOAD"]["unexpected.img"] = ("persist", 0, B, "bad")
        with self.assertRaisesRegex(RuntimeError, "forbidden"):
            self.up["ranges"]()

    def test_build_matches_only_the_system_fingerprint_descriptor(self):
        source = self.up["SOURCE"]
        data = bytearray(avb(source).ljust(16*B, b"\0"))
        self.assertEqual(self.up["stock_build"](data), source)
        struct.pack_into(">Q", data, 104, 0)  # old property bytes remain outside the table
        self.assertEqual(self.up["stock_build"](data), "unrecognized")

    def test_lp_copy_and_table_corruption(self):
        path = self.root / "super.img"
        data = bytearray(lp())
        data[-1] ^= 1
        path.write_bytes(data)
        with self.assertRaisesRegex(RuntimeError, "copies differ"):
            self.up["check_source_lp"](path)
        data[-1] ^= 1
        for i in range(6):
            data[3*B + 65536*i + 256] ^= 1
        path.write_bytes(data)
        with self.assertRaisesRegex(RuntimeError, "SHA-256"):
            self.up["check_source_lp"](path)


def gpts(layout, active="a", unbootable=False):
    """Small paired Qualcomm-style GPTs with real CRCs and six UFS LUNs."""
    result = {}
    for lun in range(6):
        entries = bytearray(4*B)
        partitions = [(name, start, count) for name, (n, start, count) in layout.items() if n == lun]
        for i, (name, start, count) in enumerate(partitions):
            flags = 1 << 50 if name == "boot_" + active else 0
            if name == "boot_a" and unbootable:
                flags |= 1 << 55
            struct.pack_into("<16s16sQQQ72s", entries, 128*i, b"type", bytes([i+1]), start, start+count-1,
                             flags, name.encode("utf-16le"))

        def header(here, other, offset):
            h = bytearray(B)
            struct.pack_into("<8sIIIIQQQQ16sQIII", h, 0, b"EFI PART", 65536, 92, 0, 0, here, other,
                             6, 995, b"guid", offset, 128, 128, zlib.crc32(entries))
            struct.pack_into("<I", h, 16, zlib.crc32(h[:92]))
            return bytes(h)

        result[f"gpt_main{lun}.bin"] = bytes(B) + header(1, 1000, 2) + bytes(entries)
        result[f"gpt_backup{lun}.bin"] = bytes(entries) + header(1000, 1, 996)
    return result


def lp():
    data = bytearray(99*B)
    for offset in (B, 2*B):
        struct.pack_into("<II32xIII", data, offset, 0x616C4467, 52, 65536, 3, B)
        data[offset+8:offset+40] = hashlib.sha256(data[offset:offset+52]).digest()
    for i in range(6):
        off = 3*B + i*65536
        struct.pack_into("<4sHHI", data, off, b"0PLA", 10, 2, 256)
        struct.pack_into("<III", data, off+80, 0, 1, 52)
        struct.pack_into("<36sIIII", data, off+256, b"system_a", 1, 0, 1, 0)
        for j in range(7):
            struct.pack_into("<QIQI", data, off+256+728+j*24, 8, 0, (99+j)*8, 0)
        struct.pack_into("<I", data, off+44, 1104)
        data[off+48:off+80] = hashlib.sha256(data[off+256:off+256+1104]).digest()
        data[off+12:off+44] = hashlib.sha256(data[off:off+256]).digest()
    return bytes(data)


def avb(build, index=1):
    data = bytearray(B)
    data[:4] = b"AVB0"
    struct.pack_into(">QQ", data, 12, 16, 2048)
    struct.pack_into(">QQ", data, 64, 0, 3)
    struct.pack_into(">Q", data, 112, index)
    data[272:275] = b"key"
    key = b"com.android.build.system.fingerprint"
    value = f"Lenovo/TB710FU/TB710FU:16/ID/{build}:user/release-keys".encode()
    prop = struct.pack(">QQ", len(key), len(value)) + key + b"\0" + value + b"\0"
    prop += bytes(-len(prop) % 8)
    struct.pack_into(">QQ", data, 96, 512-272, len(prop)+16)
    struct.pack_into(">QQ", data, 512, 0, len(prop))
    data[528:528+len(prop)] = prop
    return bytes(data)


class Firehose:
    def __init__(self, layout, build):
        self.tables = gpts(layout)
        self.disks = [bytearray(B*512) for _ in range(6)]
        self.reads, self.writes, self.boot = [], [], []
        self.skipresponse, self.modules = False, object()
        self.cfg = SimpleNamespace(SECTOR_SIZE_IN_BYTES=B, MaxPayloadSizeToTargetInBytes=B)
        self.supported_functions = ["program", "setbootablestoragedrive"]
        self.fail_read = self.fail_write = self.bad_digest = False
        for name, (lun, start, count) in layout.items():
            data = lp() if name == "super" else avb(build)
            self.disks[lun][start*B:(start+count)*B] = data.ljust(count*B, b"\0")

    def cmd_getstorageinfo(self):
        info = dict(serial_num=1234, mem_type="UFS", page_size=B, num_physical=6, prod_name="test")
        return json.dumps({"storage_info": info}), SimpleNamespace(resp=True)

    def cmd_read_buffer(self, lun, start, count, display):
        side = {0: "main", 996: "backup"}[start]
        return SimpleNamespace(resp=True, data=self.tables[f"gpt_{side}{lun}.bin"])

    def cmd_read(self, lun, start, count, path, display):
        self.reads.append((lun, start, count))
        Path(path).write_bytes(self.disks[lun][start*B:(start+count)*B-int(self.fail_read)])
        return True

    def xmlsend(self, xml):
        cmd = ET.fromstring(xml)[0]
        assert cmd.tag == "getsha256digest"
        lun, start, count = map(int, (cmd.get(k) for k in (
            "physical_partition_number", "start_sector", "num_partition_sectors")))
        value = digest(self.disks[lun][start*B:(start+count)*B])
        return SimpleNamespace(resp=True, log=["00"*32 if self.bad_digest and self.writes else value], data=b"")

    def cmd_program_buffer(self, lun, start, data, display):
        assert self.modules is None
        self.writes.append((lun, start, len(data)//B))
        self.disks[lun][start*B:start*B+len(data)] = data
        return not self.fail_write

    def cmd_setbootablestoragedrive(self, lun):
        self.boot.append(lun)
        return True


class MockEDLTests(unittest.TestCase):
    """Both complete launch paths against a tiny, in-memory six-LUN device."""
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="stock mock ")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.out, self.folder = self.root / "backup", self.root / "image"
        self.folder.mkdir()
        self.up, self.back = module("upgrade"), module("backup")
        self.bridge = self.up["bridge"]
        self.layout = {"super": (0, 10, 110), "persist": (0, 6, 2), "vbmeta_system_a": (0, 121, 16),
                       "xbl_a": (1, 6, 1), "xbl_b": (2, 6, 1), "ddr": (3, 6, 2),
                       "boot_b": (4, 200, 1), "modemst1": (5, 6, 2), "modemst2": (5, 8, 2)}
        for i, name in enumerate(self.up["RECOVERY"]):
            self.layout.setdefault(name, (4, 8 + 18*i, 16 if name == "vbmeta_a" else 1))
        self.fh = Firehose(self.layout, self.up["SOURCE"])
        self.loader = self.folder / self.up["LOADER"]
        self.loader.write_bytes(b"test programmer")
        self.main_calls = 0
        for scope in (self.up, self.back):
            scope.update(RECOVERY={name: self.layout[name] for name in scope["RECOVERY"]}, CHUNK=8*B,
                         LOADER_SHA=digest(self.loader.read_bytes()), awake=mock.Mock(),
                         preflight=lambda _: dict(client="/mock/edl-host", loader=str(self.loader), libusb="mock"))
        for name, data in self.fh.tables.items():
            (self.folder / name).write_bytes(data)
        for name in self.up["OPAQUE"] + ["build.prop"]:
            (self.folder / name).write_bytes(name.encode())
        for key, names in (("GPT_SHA", self.up["GPT_FILES"]), ("OPAQUE_SHA", self.up["OPAQUE"]),
                           ("BUILD_SHA", ["build.prop"])):
            self.up[key] = digest(b"".join((self.folder / n).read_bytes() for n in sorted(names)))
        for name, (label, _, _, _) in self.up["PAYLOAD"].items():
            offset, data = 0, avb(self.up["TARGET"], 2)
            if name == "super_1.img":
                data = lp()
            elif label == "super":
                offset = 97 + int(name[6])
                data = bytes([offset]) * B
            (self.folder / name).write_bytes(data)
            self.up["PAYLOAD"][name] = (label, offset, len(data), digest(data))

    def fake_bridge(self, request, response):
        self.main_calls += 1
        self.assertEqual(Path(request["loader"]).read_bytes(), b"test programmer")
        self.assertEqual(request["client"], "/mock/edl-host")
        self.assertEqual(request["libusb"], "mock")
        self.bridge.perform(self.fh, request)
        response.write_text('{"ok":true}')

    def invoke(self, scope, execute=True, confirm=None, serial=None):
        out = io.StringIO()
        args = ["-", str(SCRIPTS), str(self.root)]
        args += ["--out", str(self.out)] if scope is self.back else ["--firmware", str(self.folder)]
        if scope is self.up and execute:
            args.extend(["--backup", str(self.out)])
        if serial is not None:
            args.extend(["--serial", serial])
        if execute:
            args.append("--execute")
        with mock.patch.object(sys, "argv", args), contextlib.redirect_stdout(out), \
             mock.patch.object(self.bridge, "main", self.fake_bridge), mock.patch.object(os, "isatty", return_value=True), \
             mock.patch.dict(scope, {"confirm": confirm or mock.Mock()}):
            scope["main"]()
        return out.getvalue()

    def test_previews_are_offline_and_side_effect_free(self):
        self.assertIn("DRY RUN", self.invoke(self.back, False))
        self.assertFalse(self.out.exists())
        text = self.invoke(self.up, False)
        for phrase in ("DRY RUN", "PROTECTED", "persist", "modemst1", "userdata", "UPGRADE 059",
                       "ZUI_17.5.04.059_260327_ROW", "ro.boot.slot_suffix", "capture-stock-baseline.sh", "gb-installer"):
            self.assertIn(phrase, text)
        self.assertEqual(self.main_calls, 0)
        self.assertEqual(self.fh.reads + self.fh.writes, [])

    def test_backup_to_verified_upgrade(self):
        self.invoke(self.back)
        self.assertTrue(self.fh.reads)
        self.assertFalse(self.fh.writes or self.fh.boot)
        info = json.loads((self.out / "backup-manifest.json").read_bytes())
        self.assertEqual(len(info["hashes"]), 22)
        self.assertEqual(info["build"], self.up["SOURCE"])
        self.assertEqual(info["identity"]["serial"], "1234")
        for line in (self.out / "SHA256SUMS").read_text().splitlines():
            pin, name = line.split("  ")
            self.assertEqual(digest((self.out / name).read_bytes()), pin)
        before = [bytes(disk) for disk in self.fh.disks]
        confirm = mock.Mock()
        self.assertIn("Boot LUN 1 acknowledged", self.invoke(self.up, confirm=confirm))
        confirm.assert_called_once_with()
        self.assertEqual(self.main_calls, 2)
        self.assertEqual(self.fh.boot, [1])
        self.assertGreater(len(self.fh.writes), 16)  # chunked LP metadata
        expected = [bytearray(data) for data in before]
        for name, (lun, start, count) in self.up["ranges"]().items():
            expected[lun][start*B:(start+count)*B] = (self.folder / name).read_bytes()
        self.assertEqual(self.fh.disks, expected)
        self.assertTrue(all(lun in (0, 4) for lun, _, _ in self.fh.writes))
        self.assertEqual(self.fh.disks[0][6*B:8*B], before[0][6*B:8*B])

    def flat_backup(self):
        self.out.mkdir()
        hashes = {}
        names = list(self.up["RECOVERY"]) + ["modemst1", "modemst2"]
        for name in names:
            lun, start, sectors = self.layout[name]
            data = self.fh.disks[lun][start*B:(start+sectors)*B]
            (self.out / (name + ".bin")).write_bytes(data)
            hashes[name + ".bin"] = digest(data)
        (self.out / "SHA256SUMS").write_bytes(self.up["sums"](hashes))

    def test_flat_macbook_capture_requires_probe_serial_and_live_matching_layout(self):
        self.flat_backup()
        with self.assertRaisesRegex(RuntimeError, "require --serial"):
            self.invoke(self.up)
        with self.assertRaisesRegex(RuntimeError, "wrong UFS"):
            self.invoke(self.up, serial="9999")
        with mock.patch.object(self.fh, "tables", gpts(self.layout, "b")):
            with self.assertRaisesRegex(RuntimeError, "slot A active"):
                self.invoke(self.up, serial="1234")
        self.assertFalse(self.fh.writes)
        self.assertIn("Boot LUN 1 acknowledged", self.invoke(self.up, serial="1234"))
        self.assertEqual(self.fh.boot, [1])
        self.assertFalse((self.out / "backup-manifest.json").exists())

    def test_flat_macbook_checks_all_hashes_and_rejects_incomplete_or_mixed_sets(self):
        self.flat_backup()
        sums = self.out / "SHA256SUMS"
        original = sums.read_text()
        sums.write_text("".join(s for s in original.splitlines(True) if "pvmfw" not in s))
        with self.assertRaisesRegex(RuntimeError, "pvmfw_a.bin"):
            self.invoke(self.up, serial="1234")
        sums.write_text(original)
        (self.out / "modemst1.bin").write_bytes(b"changed")
        with self.assertRaisesRegex(RuntimeError, "modemst1.bin"):
            self.invoke(self.up, serial="1234")
        (self.out / "boot_a.img").write_bytes(b"unexpected")
        with self.assertRaisesRegex(RuntimeError, "ambiguous"):
            self.invoke(self.up, serial="1234")
        self.assertEqual(self.main_calls, 0)

    def test_native_backup_serial_must_match(self):
        self.invoke(self.back)
        with self.assertRaisesRegex(RuntimeError, "serial differs"):
            self.invoke(self.up, serial="9999")
        self.assertEqual(self.main_calls, 1)
        self.assertFalse(self.fh.writes)

    def test_short_read_leaves_no_manifest(self):
        self.fh.fail_read = True
        with self.assertRaisesRegex(RuntimeError, "short read"):
            self.invoke(self.back)
        self.assertFalse((self.out / "backup-manifest.json").exists())
        self.assertFalse(self.fh.writes)

    def test_corrupt_payload_or_opaque_inventory(self):
        for name in ("super_7.img", "patch4.x", "gpt_main0.bin", "build.prop", self.up["LOADER"]):
            path = self.folder / name
            original = path.read_bytes()
            path.write_bytes(bytes(len(original)))
            with self.subTest(name=name), self.assertRaisesRegex(RuntimeError, "SHA-256"):
                self.invoke(self.up, False)
            path.write_bytes(original)
        self.assertEqual(self.main_calls, 0)

    def test_decline_and_damaged_backup_precede_usb(self):
        self.invoke(self.back)
        with self.assertRaisesRegex(RuntimeError, "declined"):
            self.invoke(self.up, confirm=mock.Mock(side_effect=RuntimeError("declined")))
        (self.out / "persist.img").write_bytes(bytes(B*2))
        with self.assertRaisesRegex(RuntimeError, "SHA-256"):
            self.invoke(self.up)
        self.assertEqual(self.main_calls, 1)
        self.assertFalse(self.fh.writes)

    def test_changed_original_or_device_never_programs(self):
        self.invoke(self.back)
        original = self.fh.cmd_getstorageinfo
        with mock.patch.object(self.fh, "cmd_getstorageinfo",
                               return_value=(original()[0].replace("1234", "9876"), original()[1])):
            with self.assertRaisesRegex(RuntimeError, "wrong UFS"):
                self.invoke(self.up)
        with mock.patch.object(self.fh, "tables", gpts(self.layout, "b")):
            with self.assertRaisesRegex(RuntimeError, "live GPT"):
                self.invoke(self.up)
        self.fh.disks[0][6*B] ^= 1
        with self.assertRaisesRegex(RuntimeError, "live persist"):
            self.invoke(self.up)
        self.assertFalse(self.fh.writes or self.fh.boot)

    def test_bad_gpt_crc_and_overlapping_partitions(self):
        self.fh.tables["gpt_backup4.bin"] = bytes(5*B)
        with self.assertRaisesRegex(RuntimeError, "GPT"):
            self.up["parse_gpts"](self.fh.tables)
        self.layout["calibration"] = (4, self.layout["boot_a"][1], 1)
        with self.assertRaisesRegex(RuntimeError, "overlap"):
            self.up["parse_gpts"](gpts(self.layout))

    def test_slot_a_must_be_active_and_bootable(self):
        for tables in (gpts(self.layout, active="b"), gpts(self.layout, unbootable=True)):
            self.assertNotEqual(self.up["parse_gpts"](tables)[1], "a")

    def test_rollback_rejected_before_upgrade_usb(self):
        _, start, _ = self.layout["boot_a"]
        self.fh.disks[4][start*B:(start+1)*B] = avb(self.up["SOURCE"], 3)
        self.invoke(self.back)
        with self.assertRaisesRegex(RuntimeError, "rollback"):
            self.invoke(self.up)
        self.assertEqual(self.main_calls, 1)
        self.assertFalse(self.fh.writes)

    def test_early_clean_edl_exit_is_not_success(self):
        with mock.patch.object(self, "fake_bridge", side_effect=SystemExit(0)):
            with self.assertRaisesRegex(RuntimeError, "exited early"):
                self.invoke(self.back)
        self.assertFalse((self.out / "backup-manifest.json").exists())

    def test_nack_stops_immediately_without_boot_selection(self):
        self.invoke(self.back)
        self.fh.fail_write = True
        with self.assertRaisesRegex(RuntimeError, "program failed"):
            self.invoke(self.up)
        self.assertEqual(len(self.fh.writes), 1)
        self.assertFalse(self.fh.boot)

    def test_post_write_digest_failure_stops_before_boot_selection(self):
        self.invoke(self.back)
        self.fh.bad_digest = True
        with self.assertRaisesRegex(RuntimeError, "post-write SHA-256"):
            self.invoke(self.up)
        self.assertEqual(len(self.fh.writes), 1)
        self.assertFalse(self.fh.boot)


if __name__ == "__main__":
    unittest.main()
