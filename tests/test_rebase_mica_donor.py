"""Offline unit tests for scripts/rebase-mica-donor.sh.

No device, donor download, Docker daemon, or signing keys required.
"""

import hashlib
import io
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import types
import unittest
import xml.etree.ElementTree as ET
import zipfile

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/rebase-mica-donor.sh"

# Load the exact embedded Python module without executing main().
mod = types.ModuleType("rebase_mica_donor")
mod.__file__ = str(SCRIPT)
program = SCRIPT.read_text(encoding="utf-8").split("<<'PY'\n", 1)[1].rsplit("\nPY\n", 1)[0]
exec(compile(program, str(SCRIPT), "exec"), vars(mod))


def cli(*args):
    return subprocess.run([str(SCRIPT), *map(str, args)], capture_output=True, text=True)


def make_erofs_image(num_blocks=4, *, feature_incompat=0x1, compr_algs=0x1,
                     build_time=1230768000, build_time_nsec=0, extra_devices=0, dirblkbits=0):
    data = bytearray(num_blocks * 4096)
    sb_off = 1024
    data[sb_off:sb_off + 4] = b"\xe2\xe1\xf5\xe0"
    data[sb_off + 12] = 12  # 4 KiB blocks
    struct.pack_into("<H", data, sb_off + 14, 36)
    struct.pack_into("<Q", data, sb_off + 16, 10)
    struct.pack_into("<Q", data, sb_off + 24, build_time)
    struct.pack_into("<I", data, sb_off + 32, build_time_nsec)
    struct.pack_into("<I", data, sb_off + 36, num_blocks)
    data[sb_off + 48:sb_off + 64] = bytes(range(16))
    struct.pack_into("<I", data, sb_off + 80, feature_incompat)
    struct.pack_into("<H", data, sb_off + 84, compr_algs)
    struct.pack_into("<H", data, sb_off + 86, extra_devices)
    data[sb_off + 90] = dirblkbits
    # Distinct payload marker on last block
    data[-16:] = b"EROFS_END_MARKER"
    return bytes(data)


def make_avb_vbmeta_blob(props):
    tool = mod.avb.Avb()
    return tool._generate_vbmeta_blob(
        algorithm_name="NONE",
        key_path=None,
        public_key_metadata_path=None,
        descriptors=[],
        chain_partitions_use_ab=None,
        chain_partitions_do_not_use_ab=None,
        rollback_index=0,
        flags=0,
        rollback_index_location=0,
        props=[f"{k}:{v}" for k, v in props.items()],
        props_from_file=None,
        kernel_cmdlines=None,
        setup_rootfs_from_kernel=None,
        ht_desc_to_setup=None,
        include_descriptors_from_image=None,
        signing_helper=None,
        signing_helper_with_files=None,
        release_string=None,
        append_to_release_string=None,
        required_libavb_version_minor=0,
    )


def make_synthetic_recovery_zip(zip_path, part_payloads, vbmeta_props=None):
    """Construct a valid miniature GPT + Android LP super + EROFS payloads inside a ZIP."""
    # Layout in 512-byte sectors:
    # LBA 0: protective MBR
    # LBA 1: GPT header
    # LBA 2..33: GPT entries (128 * 128 = 16384 B = 32 sectors)
    # LBA 64..: super partition
    super_lba = 64
    super_start = super_lba * 512
    # Inside super:
    # 0..4096: empty
    # 4096: LP geometry (52 B)
    # 12288: LP header (128 B) + LP tables
    # 65536 (sector 128): start of logical partition extents
    first_data_sector = 128  # 64 KiB inside super
    cur_sector = first_data_sector

    part_entries = bytearray()
    extent_entries = bytearray()
    super_data = bytearray(first_data_sector * 512)

    ext_idx = 0
    for idx, (name, (erofs_bytes, extra_pad)) in enumerate(part_payloads.items()):
        total_bytes = len(erofs_bytes) + extra_pad
        assert total_bytes % 512 == 0
        num_sectors = total_bytes // 512

        pe = bytearray(52)
        pe[:len(name)] = name.encode("ascii")
        struct.pack_into("<III", pe, 40, ext_idx, 1, 0)
        part_entries.extend(pe)

        ee = bytearray(24)
        struct.pack_into("<QIQI", ee, 0, num_sectors, 0, cur_sector, 0)
        extent_entries.extend(ee)
        ext_idx += 1

        # Append EROFS payload + trailing padding (simulating AVB hashtree + footer)
        blob = bytearray(erofs_bytes)
        if extra_pad:
            blob.extend(b"\xaa" * extra_pad)
        super_data.extend(blob)
        cur_sector += num_sectors

    super_size = len(super_data)
    group_entry = bytearray(48)
    group_entry[:len(b"main")] = b"main"
    struct.pack_into("<Q", group_entry, 40, super_size)

    dev_entry = bytearray(64)
    struct.pack_into("<Q", dev_entry, 0, first_data_sector)
    struct.pack_into("<Q", dev_entry, 16, super_size)
    dev_entry[24:29] = b"super"

    tables = bytes(part_entries + extent_entries + group_entry + dev_entry)
    part_off = 0
    ext_off = len(part_entries)
    grp_off = ext_off + len(extent_entries)
    dev_off = grp_off + len(group_entry)

    # LP geometry (52 B) at super + 4096
    geom = bytearray(52)
    struct.pack_into("<II", geom, 0, 0x616C4467, 52)
    struct.pack_into("<III", geom, 40, 65536, 2, 4096)
    geom[8:40] = hashlib.sha256(geom).digest()
    super_data[4096:4096 + 52] = geom

    # LP header (128 B) at super + 12288
    hdr = bytearray(128)
    struct.pack_into("<IHHI", hdr, 0, 0x414C5030, 10, 0, 128)
    struct.pack_into("<I", hdr, 44, len(tables))
    hdr[48:80] = hashlib.sha256(tables).digest()
    struct.pack_into("<III", hdr, 80, part_off, len(part_payloads), 52)
    struct.pack_into("<III", hdr, 92, ext_off, len(part_payloads), 24)
    struct.pack_into("<III", hdr, 104, grp_off, 1, 48)
    struct.pack_into("<III", hdr, 116, dev_off, 1, 64)
    hdr[12:44] = hashlib.sha256(hdr).digest()
    super_data[12288:12288 + 128] = hdr
    super_data[12288 + 128:12288 + 128 + len(tables)] = tables

    # Optional standalone vbmeta_system_a right after super
    vb_blob = b""
    if vbmeta_props:
        raw_vb = make_avb_vbmeta_blob(vbmeta_props)
        vb_blob = raw_vb.ljust(65536, b"\x00")

    super_sectors = super_size // 512
    vb_lba = super_lba + super_sectors
    vb_sectors = len(vb_blob) // 512
    total_sectors = vb_lba + vb_sectors + 34

    disk = bytearray(total_sectors * 512)
    # GPT header at LBA 1
    gpt_hdr = bytearray(92)
    gpt_hdr[:8] = b"EFI PART"
    struct.pack_into("<I", gpt_hdr, 12, 92)
    struct.pack_into("<Q", gpt_hdr, 72, 2)     # entries_lba
    struct.pack_into("<I", gpt_hdr, 80, 128)   # num_entries
    struct.pack_into("<I", gpt_hdr, 84, 128)   # entry_size
    disk[512:512 + 92] = gpt_hdr

    def write_gpt_entry(slot, name, first_lba, last_lba):
        off = 1024 + slot * 128
        disk[off:off + 16] = b"\x01" * 16  # non-zero type GUID
        struct.pack_into("<QQ", disk, off + 32, first_lba, last_lba)
        enc = name.encode("utf-16-le")
        disk[off + 56:off + 56 + len(enc)] = enc

    write_gpt_entry(0, "super", super_lba, super_lba + super_sectors - 1)
    disk[super_start:super_start + super_size] = super_data
    if vb_blob:
        write_gpt_entry(1, "vbmeta_system_a", vb_lba, vb_lba + vb_sectors - 1)
        disk[vb_lba * 512:vb_lba * 512 + len(vb_blob)] = vb_blob

    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("android-desktop_signed_recovery_image.bin", bytes(disk))
    return bytes(disk)


class CommandLineTests(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name)
        self.r2 = self.root / "r2-base"
        self.r2.mkdir()
        self.donor = self.root / "donor"
        self.donor.mkdir()
        self.out = self.root / "out-release"

    def rejected(self, fragment, *args):
        res = cli("--donor", self.donor, "--r2-base", self.r2, *args)
        self.assertNotEqual(res.returncode, 0, res.stdout)
        self.assertIn(fragment, res.stderr)
        self.assertFalse(self.out.exists())

    def test_executable_help_and_validation(self):
        self.assertTrue(os.access(SCRIPT, os.X_OK), "scripts/rebase-mica-donor.sh must be chmod 755")
        res = cli("--help")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("--with-all-optimizations", res.stdout)
        self.assertIn("--plan", res.stdout)
        self.rejected("--out is required", "--with-all-optimizations")
        self.rejected("repeated option", "--plan", "--with-bluetooth", "--with-bluetooth")
        self.rejected("unrecognized arguments", "--plan", "--nonexistent-flag")
        self.rejected("require 2 <=", "--plan", "--version", "1")
        self.rejected("require 2 <=", "--plan", "--version", "5", "--min-version", "6")

    def test_refuses_existing_and_nested_outputs(self):
        existing = self.root / "exists"
        existing.mkdir()
        self.rejected("already exists", "--out", existing)
        self.rejected("outside", "--out", self.r2 / "nested")
        self.rejected("outside", "--out", self.donor / "nested")

    def test_with_all_optimizations_and_korean_kl_implications(self):
        args = mod.arguments([
            "--donor", str(self.donor),
            "--r2-base", str(self.r2),
            "--plan",
            "--with-all-optimizations",
        ])
        for attr in (
            "with_peripherals", "with_korean_kl", "with_touch_pen", "with_tablet_mode_bridge",
            "with_display_144hz", "with_power_tuning", "with_memory_tuning",
            "with_desktop_ui_cleanup", "with_phone_link_fix", "with_bluetooth", "with_row_dtb",
            "with_landscape_boot", "with_offline_oobe", "block_donor_ota",
        ):
            self.assertTrue(getattr(args, attr), f"expected {attr}=True")
        self.assertFalse(args.keep_debuggable, "N5 fix: keep_debuggable must default to False")
        self.assertFalse(args.keep_legacy_virt_bundles, "legacy virt bundles must default to False")

        kr = mod.arguments(["--donor", str(self.donor), "--r2-base", str(self.r2), "--plan", "--with-korean-kl"])
        self.assertTrue(kr.with_peripherals)
        self.assertTrue(kr.with_korean_kl)


class GptLpStreamingTests(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name)

    def test_streaming_extract_from_recovery_zip_stops_at_erofs_size(self):
        sys_img = make_erofs_image(num_blocks=3)
        prod_img = make_erofs_image(num_blocks=5)
        ext_img = make_erofs_image(num_blocks=2)
        zip_path = self.root / "recovery.zip"
        props = {
            "com.android.build.product.fingerprint": "Dell/mica/mica:17/CL3B.260622.301.R2/17068098:user/release-keys",
            "com.android.build.system.security_patch": "2026-11-05",
        }
        # Add generous trailing hashtree/padding that MUST NOT be written to disk
        make_synthetic_recovery_zip(
            zip_path,
            {
                "system_a": (sys_img, 16384),
                "product_a": (prod_img, 32768),
                "system_ext_a": (ext_img, 8192),
            },
            vbmeta_props=props,
        )
        out_dir = self.root / "extracted"
        info = mod.extract_donor_from_zip(zip_path, out_dir)
        self.assertEqual(info["source_kind"], "recovery_zip")
        self.assertEqual(info["avb_props"]["com.android.build.product.fingerprint"],
                         props["com.android.build.product.fingerprint"])
        for short, expected in (("system", sys_img), ("product", prod_img), ("system_ext", ext_img)):
            p = info["partitions"][short]["path"]
            self.assertEqual(p.stat().st_size, len(expected), f"{short} must stop strictly at erofs_bytes")
            self.assertEqual(p.read_bytes(), expected)
            self.assertEqual(info["partitions"][short]["superblock"]["repack_mode"], "incremental")

    def test_load_donor_from_dir_supports_suffixed_and_unsuffixed(self):
        donor_dir = self.root / "dir_donor"
        donor_dir.mkdir()
        sys_img = make_erofs_image(2)
        prod_img = make_erofs_image(3)
        ext_img = make_erofs_image(2)
        (donor_dir / "system_a.img").write_bytes(sys_img + b"\x00" * 4096)
        (donor_dir / "product.img").write_bytes(prod_img)
        (donor_dir / "system_ext_a.img").write_bytes(ext_img)
        out_dir = self.root / "staged"
        info = mod.load_donor_from_dir(donor_dir, out_dir)
        self.assertEqual(info["partitions"]["system"]["path"].read_bytes(), sys_img)
        self.assertEqual(info["partitions"]["product"]["path"].read_bytes(), prod_img)
        self.assertEqual(info["partitions"]["system_ext"]["path"].read_bytes(), ext_img)

    def test_erofs_superblock_compatibility_classification(self):
        compat = mod.inspect_erofs_superblock(make_erofs_image(2, feature_incompat=0x1, compr_algs=0x1))
        self.assertTrue(compat["kernel_6_1_128_compatible"])
        self.assertEqual(compat["repack_mode"], "incremental")

        for kwargs in (
            {"feature_incompat": 0x80},
            {"compr_algs": 0x8},
            {"build_time_nsec": 123},
            {"extra_devices": 1},
            {"dirblkbits": 1},
        ):
            with self.subTest(kwargs=kwargs):
                res = mod.inspect_erofs_superblock(make_erofs_image(2, **kwargs))
                self.assertFalse(res["kernel_6_1_128_compatible"])
                self.assertEqual(res["repack_mode"], "full")

    def test_lp_geometry_checksum_tamper_rejected(self):
        geom = bytearray(52)
        struct.pack_into("<II", geom, 0, 0x616C4467, 52)
        struct.pack_into("<III", geom, 40, 65536, 2, 4096)
        geom[8:40] = hashlib.sha256(geom).digest()
        self.assertEqual(mod.parse_lp_geometry(bytes(geom))["logical_block_size"], 4096)
        geom[48] ^= 0xFF
        with self.assertRaisesRegex(ValueError, "SHA-256"):
            mod.parse_lp_geometry(bytes(geom))


class SemanticBuildPropTests(unittest.TestCase):
    def test_edit_build_prop_updates_removes_appends_idempotently(self):
        orig = (
            "# header\n"
            "ro.setupwizard.require_network=any\n"
            "bluetooth.a2dp.source.aac_priority.config=-1\n"
            "bluetooth.a2dp.source.ldac_priority.config=5000\n"
            "bluetooth.hci.msft_vendor_opcode=64542\n"
            "mmd.zram.size=150%\n"
            "# end of file\n"
        ).encode("utf-8")

        edited = mod.edit_build_prop(
            orig,
            set_props={"mmd.zram.size": "50%", "ro.setupwizard.enable_bypass": "true"},
            remove_keys={"bluetooth.hci.msft_vendor_opcode"},
            remove_if_value={
                "ro.setupwizard.require_network": "any",
                "bluetooth.a2dp.source.aac_priority.config": "-1",
                "bluetooth.a2dp.source.ldac_priority.config": "-1",
            },
            comment="TB710FU test",
        )
        props = mod.parse_build_prop(edited)
        self.assertNotIn("ro.setupwizard.require_network", props)
        self.assertNotIn("bluetooth.a2dp.source.aac_priority.config", props)
        self.assertEqual(props["bluetooth.a2dp.source.ldac_priority.config"], "5000")
        self.assertNotIn("bluetooth.hci.msft_vendor_opcode", props)
        self.assertEqual(props["mmd.zram.size"], "50%")
        self.assertEqual(props["ro.setupwizard.enable_bypass"], "true")
        self.assertTrue(edited.decode().rstrip().endswith("# end of file"))

        # Idempotence check
        edited_twice = mod.edit_build_prop(
            edited,
            set_props={"mmd.zram.size": "50%", "ro.setupwizard.enable_bypass": "true"},
            remove_keys={"bluetooth.hci.msft_vendor_opcode"},
            remove_if_value={
                "ro.setupwizard.require_network": "any",
                "bluetooth.a2dp.source.aac_priority.config": "-1",
                "bluetooth.a2dp.source.ldac_priority.config": "-1",
            },
            comment="TB710FU test",
        )
        self.assertEqual(edited_twice, edited)

    def test_edit_build_prop_rejects_nul_and_conflicts(self):
        with self.assertRaisesRegex(ValueError, "NUL"):
            mod.edit_build_prop(b"a=1\x00\n", set_props={"a": "2"})
        with self.assertRaisesRegex(ValueError, "conflicting"):
            mod.edit_build_prop(b"a=1\n", set_props={"a": "2"}, remove_keys={"a"})


class VintfAndDefaultPermissionsTests(unittest.TestCase):
    def test_vintf_compatibility_matrix_canonical_merge_and_dedup(self):
        donor = (
            '<compatibility-matrix version="9.0" type="framework">\n'
            '    <hal format="aidl"><name>android.hardware.audio</name><version>1</version></hal>\n'
            '    <hal format="aidl"><name>vendor.dolby.dvs</name><interface><name>IDvs</name><instance>default</instance></interface></hal>\n'
            '    <sepolicy><sepolicy-version>34.0</sepolicy-version></sepolicy>\n'
            '</compatibility-matrix>\n'
        ).encode("utf-8")
        r2 = (
            '<compatibility-matrix version="9.0" type="framework">\n'
            '    <hal format="aidl"><name>vendor.dolby.dvs</name><interface><name>IDvs</name><instance>default</instance></interface></hal>\n'
            '    <hal format="aidl"><name>vendor.lenovo.hardware.battery</name><version>5</version><interface><name>IBattery</name><instance>default</instance></interface></hal>\n'
            '</compatibility-matrix>\n'
        ).encode("utf-8")

        merged = mod.merge_vintf_compatibility_matrix(
            donor, r2, hal_names=("vendor.dolby.dvs", "vendor.lenovo.hardware.battery")
        )
        root = ET.fromstring(merged)
        names = [h.findtext("name") for h in root.findall("hal")]
        self.assertEqual(names.count("vendor.dolby.dvs"), 1, "must deduplicate canonical HAL nodes")
        self.assertEqual(names.count("vendor.lenovo.hardware.battery"), 1)
        self.assertEqual(names.count("android.hardware.audio"), 1)

        # Idempotent second merge
        merged_again = mod.merge_vintf_compatibility_matrix(
            merged, r2, hal_names=("vendor.dolby.dvs", "vendor.lenovo.hardware.battery")
        )
        self.assertEqual(merged_again, merged)

        # Reject DTD/XXE
        with self.assertRaisesRegex(ValueError, "DTD"):
            mod.merge_vintf_compatibility_matrix(b"<!DOCTYPE x><compatibility-matrix/>", r2, hal_names=())

    def test_vintf_vndk_merge_idempotent(self):
        donor = b'<manifest version="1.0" type="framework">\n</manifest>\n'
        merged = mod.merge_vintf_vndk(donor, "34")
        self.assertIn(b"<version>34</version>", merged)
        self.assertEqual(mod.merge_vintf_vndk(merged, "34"), merged)

    def test_ambient_streaming_default_permissions_editor(self):
        xml = (
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<exceptions>\n'
            '    <exception package="com.google.ambient.streaming">\n'
            '        <permission name="android.permission.POST_NOTIFICATIONS" fixed="false" />\n'
            '    </exception>\n'
            '</exceptions>\n'
        ).encode("utf-8")
        patched = mod.patch_ambient_streaming_permissions(xml)
        root = ET.fromstring(patched)
        perms = [p.attrib["name"] for p in root.findall(".//exception[@package='com.google.ambient.streaming']/permission")]
        self.assertIn("android.permission.ACCESS_LOCAL_NETWORK", perms)
        self.assertIn("android.permission.POST_NOTIFICATIONS", perms)
        # Idempotent when already present
        self.assertEqual(mod.patch_ambient_streaming_permissions(patched), patched)

        # Missing exception rejected
        with self.assertRaisesRegex(ValueError, "missing <exception"):
            mod.patch_ambient_streaming_permissions(b"<exceptions></exceptions>")


class RcEditorsAndTemplatesTests(unittest.TestCase):
    def test_update_engine_rc_stanza_editor(self):
        rc = (
            "service update_engine /system/bin/update_engine --logtostderr\n"
            "    class late_start\n"
            "    user root\n"
            "    disabled\n"
            "\n"
            "on property:ro.boot.slot_suffix=*\n"
            "    enable update_engine\n"
        ).encode("utf-8")
        out = mod.patch_update_engine_rc(rc).decode("utf-8")
        self.assertIn("service update_engine /system/bin/update_engine", out)
        self.assertIn("    disabled", out)
        self.assertNotIn("\non property:ro.boot.slot_suffix=*", out)
        self.assertNotIn("\n    enable update_engine", out)

    def test_gscutil_rc_stanza_editor(self):
        rc = (
            "# License\n"
            "on post-fs\n"
            "    mkdir /metadata/gscutil 775 hsm hsm\n"
            "    wait /dev/tpm0 10\n"
            "    exec - hsm hsm -- /system/bin/gscutil --direct-gsc \\\n"
            "        perform-os-startup\n"
        ).encode("utf-8")
        out = mod.patch_gscutil_rc(rc).decode("utf-8")
        for line in out.splitlines():
            s = line.strip()
            if s and not s.startswith("#"):
                self.fail(f"unexpected active line remaining in gscutil.rc: {line!r}")

    def test_other_daemon_rc_editors(self):
        ec = (
            "service ec_crash_collector /system/bin/ec_crash_collector\n"
            "    oneshot\n\n"
            "on property:sys.boot_completed=1\n"
            "    start ec_crash_collector\n"
        ).encode("utf-8")
        ec_out = mod.patch_ec_crash_collector_rc(ec).decode("utf-8")
        self.assertIn("    disabled", ec_out)
        self.assertNotIn("\n    start ec_crash_collector", ec_out)

        uds = (
            "service android.system.desktop.security.udsattestation /system/bin/udsattestation\n"
            "    class main\n"
            "    oneshot\n"
        ).encode("utf-8")
        self.assertIn("    disabled", mod.patch_udsattestation_rc(uds).decode("utf-8"))

    def test_templated_fingerprints_and_n1_n2_n3_n7_rcs(self):
        fp = "Dell/mica/mica:17/CL3B.260622.301.R2/17068098:user/release-keys"
        seccomp = mod.render_seccomp_compat_rc(fp).decode("ascii")
        self.assertIn(f"on post-fs && property:ro.build.fingerprint={fp}", seccomp)
        self.assertNotIn("273.R1", seccomp)
        qesd_rc = mod.render_qesdsys_host_rc(fp).decode("ascii")
        self.assertIn(f"property:ro.build.fingerprint={fp}", qesd_rc)
        qesd_bin = mod.render_qesdsys_launcher(fp).decode("ascii")
        self.assertIn(fp, qesd_bin)
        self.assertNotIn("273.R1", qesd_bin)

        disp = mod.render_display_144hz_rc().decode("ascii")
        for needle in (
            "on early-boot",
            "debug.sf.late.sf.duration 4500000",
            "debug.sf.early.sf.duration 6500000",
            "debug.sf.earlyGl.sf.duration 9500000",
            "debug.sf.late.app.duration -1",
            "debug.sf.auto_latch_unsignaled 1",
            "debug.sf.predict_hwc_composition_strategy 1",
            "debug.sf.enable_adpf_cpu_hint 1",
            "debug.sf.enable_layer_caching 1",
        ):
            self.assertIn(needle, disp)

        pen = mod.render_pen_enable_rc().decode("ascii")
        for needle in (
            "on property:sys.boot_completed=1",
            "write /proc/pen_type 5",
            "write /proc/support_pen 1",
            "write /proc/haptics 1",
            "write /proc/panel_direction 3",
            "write /proc/report_threshold 1",
        ):
            self.assertIn(needle, pen)


class RuntimeKlSelinuxAndWorkerTests(unittest.TestCase):
    def test_libandroid_runtime_patcher(self):
        elf = bytearray(128)
        elf[:6] = b"\x7fELF\x02\x01"
        struct.pack_into("<HH", elf, 16, 3, 183)
        elf[80:80 + 17] = b"dalvik.vm.usejit\x00"
        patched, off = mod.patch_libandroid_runtime(bytes(elf))
        self.assertEqual(off, 80)
        self.assertEqual(len(patched), len(elf))
        self.assertEqual(patched[80:97], b"dalvik.vm.gbjit\x00\x00")
        self.assertNotIn(b"dalvik.vm.usejit\x00", patched)

        # Duplicate rejected
        dup = bytearray(elf)
        dup[100:117] = b"dalvik.vm.usejit\x00"
        with self.assertRaisesRegex(ValueError, "unique"):
            mod.patch_libandroid_runtime(bytes(dup))

        # Non-ARM64 rejected
        x86 = bytearray(elf)
        struct.pack_into("<H", x86, 18, 62)
        with self.assertRaisesRegex(ValueError, "ARM64"):
            mod.patch_libandroid_runtime(bytes(x86))

    def test_render_kl_from_donor_generic_with_hangul(self):
        generic = (
            "key 100   ALT_RIGHT\n"
            "key 122   KANA\n"
            "key 152   LOCK\n"
            "key 248   MUTE\n"
            "key 368   LANGUAGE_SWITCH\n"
            "key 372   FULLSCREEN\n"
            "key usage 0x0d0044 STYLUS_BUTTON_PRIMARY FALLBACK_USAGE_MAPPING\n"
        ).encode("ascii")
        kb = mod.render_kl_from_donor_generic(generic, "keyboard", hangul=True)
        rules = mod.parse_kl(kb)
        self.assertEqual(rules[("key", 122)], ("LANGUAGE_SWITCH", None))
        self.assertEqual(rules[("key", 100)], ("ALT_RIGHT", None))
        self.assertEqual(rules[("usage", 0x0C038E)], ("LOCK", None))
        self.assertEqual(rules[("usage", 0x0C0391)], ("MUTE", None))
        self.assertEqual(rules[("usage", 0x0C0394)], ("FULLSCREEN", None))

        pen = mod.render_kl_from_donor_generic(generic, "pen-click", hangul=False)
        pen_rules = mod.parse_kl(pen)
        self.assertEqual(pen_rules[("usage", 0x0C0614)], ("STYLUS_BUTTON_PRIMARY", None))

    def test_selinux_contexts_and_cil_helpers(self):
        donor_fc = (
            f"{mod.REMOVE_GATEKEEPER_RULE}\n"
            "/system_ext/bin/foo u:object_r:foo_exec:s0\n"
        ).encode("utf-8")
        r2_fc = (
            "/system_ext/bin/gb-boot-logger u:object_r:gb_boot_logger_exec:s0\n"
            "/metadata/gb-port(/.*)? u:object_r:gb_boot_logger_data_file:s0\n"
            "/system_ext/bin/gb-terminal-mount u:object_r:gb_terminal_mount_exec:s0\n"
            "/system_ext/gb-vendor-seccomp(/.*)? u:object_r:vendor_configs_file:s0\n"
            "/dev/gunyah_share u:object_r:vendor_gunyah_dev:s0\n"
            "/system_ext/bin/gb-runtime-node-access u:object_r:init_exec:s0\n"
            "/system_ext/bin/gb-qesdsys u:object_r:gb_qesdsys_exec:s0\n"
            "/system_ext/gb-virt-bin-irq-v1/crosvm u:object_r:crosvm_exec:s0\n"
        ).encode("utf-8")
        fc_min = mod.patch_system_ext_file_contexts(
            donor_fc, r2_fc, keep_legacy=False,
            extra_rules=["# comment", "/system_ext/bin/gb_tablet_mode_bridge u:object_r:gb_tablet_mode_bridge_exec:s0"],
        ).decode("utf-8")
        self.assertNotIn("hal_gatekeeper_desktop_exec", fc_min)
        self.assertIn("gb_qesdsys_exec", fc_min)
        self.assertIn("gb_tablet_mode_bridge_exec", fc_min)
        self.assertNotIn("gb-virt-bin-irq-v1", fc_min)

        seapp = mod.patch_system_ext_seapp_contexts(
            f"{mod.REMOVE_TELEPHONY_SEAPP_RULE}\nuser=_app domain=untrusted_app\n".encode("utf-8")
        ).decode("utf-8")
        self.assertNotIn("com.qualcomm.telephony", seapp)
        self.assertIn("untrusted_app", seapp)

        svc = mod.patch_system_ext_service_contexts(
            f"{mod.STRONGBOX_SELECTOR} u:object_r:old:s0\n{mod.QESDSYS_SELECTOR} u:object_r:vendor_qesdk_service:s0\n".encode("utf-8")
        ).decode("utf-8")
        self.assertIn(f"{mod.STRONGBOX_SELECTOR} {mod.STRONGBOX_TARGET_LABEL}", svc)
        self.assertIn(f"{mod.QESDSYS_SELECTOR} {mod.QESDSYS_TARGET_LABEL}", svc)

        cil = mod.append_cil_fragments(
            b"(type existing)\n",
            [mod.PEN_PROC_CIL, (ROOT / "patches/tb710fu/opt/tablet-mode/gb-tb710fu-tablet-mode-bridge.cil").read_bytes()],
        ).decode("utf-8")
        for node in ("/pen_type", "/support_pen", "/haptics", "/panel_direction", "/report_threshold"):
            self.assertIn(f"(genfscon proc {node} (u object_r gb_nvt_pen_proc ((s0) (s0))))", cil)
        self.assertIn("(type gb_tablet_mode_bridge)", cil)
        m34 = mod.append_mapping_34_cil(b"(typeattributeset proc_34_0 (proc))\n").decode("utf-8")
        self.assertIn("(typeattributeset proc_34_0 (gb_nvt_pen_proc))", m34)

    def test_update_terminal_mount_worker_source_updates_all_six_pins(self):
        src = (ROOT / "crates/gb-boot-logger/examples/terminal_mount_worker.rs").read_text(encoding="utf-8")
        new_full = "1" * 64
        new_min = "2" * 64
        new_inv = "3" * 64
        updated = mod.update_terminal_mount_worker_source(
            src,
            full_sha=new_full,
            full_bytes=14000000,
            minimal_sha=new_min,
            minimal_bytes=6500000,
            inventory_sha=new_inv,
            inventory_bytes=2500,
        )
        self.assertIn(f'const FULL: &str = "{new_full}";', updated)
        self.assertIn(f'const MINIMAL: &str = "{new_min}";', updated)
        self.assertIn(f'const RUNTIME_INVENTORY: &str = "{new_inv}";', updated)
        self.assertIn("const RUNTIME_INVENTORY_BYTES: u64 = 2500;", updated)
        self.assertIn('verify(&target.join("crosvm"), 14000000, FULL)?;', updated)
        self.assertIn('verify(&target.join("crosvm_minimal"), 6500000, MINIMAL)', updated)

    def test_check_framework_res_main_user(self):
        def make_apk(arsc_bytes):
            buf = io.BytesIO()
            with zipfile.ZipFile(buf, "w") as zf:
                zf.writestr("resources.arsc", arsc_bytes)
            return buf.getvalue()

        self.assertTrue(mod.check_framework_res_main_user(make_apk(b"\x00config_experimental_designateMainUser\x00")))
        self.assertTrue(mod.check_framework_res_main_user(make_apk("config_experimental_designateMainUser".encode("utf-16-le"))))
        self.assertFalse(mod.check_framework_res_main_user(make_apk(b"unrelated_resource")))

    def test_build_pvmfw_template_blob_keeps_only_pvmfw(self):
        pvmfw = mod.avb.AvbHashDescriptor()
        pvmfw.image_size = 774144
        pvmfw.hash_algorithm = "sha256"
        pvmfw.partition_name = "pvmfw"
        pvmfw.salt = bytes.fromhex("ab" * 32)
        pvmfw.digest = bytes.fromhex("cd" * 32)

        def make_prop(k, v):
            p = mod.avb.AvbPropertyDescriptor()
            p.key = k
            p.value = v.encode("utf-8")
            return p

        fake_meta = types.SimpleNamespace(
            children={"pvmfw": pvmfw},
            props=[
                make_prop("com.android.build.pvmfw.fingerprint", "Lenovo/TB710FU/pvmfw"),
                make_prop("com.android.build.system.fingerprint", "OLD_276_R2"),
            ],
        )
        blob = mod.build_pvmfw_template_blob(fake_meta)
        props = mod.parse_avb_props_from_blob(blob)
        self.assertEqual(props, {"com.android.build.pvmfw.fingerprint": "Lenovo/TB710FU/pvmfw"})


if __name__ == "__main__":
    unittest.main()
