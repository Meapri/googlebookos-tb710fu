"""Offline tests. No tablet, R2 download, Docker or existing signing keys needed."""

from contextlib import redirect_stdout
import gzip
import io
import json
import os
from pathlib import Path
import stat
import struct
import subprocess
import sys
import tarfile
import tempfile
import types
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/pack-custom-r2.sh"
# Load the exact embedded Python without adding a test-mode flag to the packager.
pack = types.ModuleType("pack_custom_r2")
pack.__file__ = str(SCRIPT)
program = SCRIPT.read_text().split("<<'PY'\n", 1)[1].rsplit("\nPY\n", 1)[0]
exec(compile(program, str(SCRIPT), "exec"), vars(pack))


def cli(*args):
    return subprocess.run([str(SCRIPT), *map(str, args)], capture_output=True, text=True)


class CommandLine(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.base = self.root / "base"
        self.base.mkdir()
        self.out = self.root / "new"

    def rejected(self, fragment, *args):
        result = cli("--base-release", self.base, *args)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(fragment, result.stderr)
        self.assertFalse(self.out.exists())

    def test_usage_and_no_accidental_build(self):
        self.assertTrue(os.access(SCRIPT, os.X_OK))
        result = cli("--help")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--dry-run", result.stdout)
        self.rejected("--out is required", "--with-peripherals")
        self.rejected("at least one", "--out", self.out)
        self.rejected("unrecognized arguments", "--with-ble")
        self.rejected("repeated option", "--with-bluetooth", "--with-bluetooth")
        self.rejected("require 2 <=", "--plan", "--version", "1")
        self.rejected("require 2 <=", "--plan", "--version", "4", "--min-version", "5")

    def test_partial_bundle_never_reaches_packaging(self):
        for count in range(3):
            with self.subTest(count=count):
                self.rejected("--with-4g-vm", "--out", self.out, "--with-4g-vm",
                              *["Image", "crosvm"][:count])
        self.rejected("--with-4g-vm", "--plan", "--with-4g-vm", "Image", "vmm", "--with-bluetooth")
        path = self.root / "R2"
        path.write_bytes(b"R2")
        self.rejected("4 GiB kernel", "--plan", "--with-4g-vm", path, path, path)

    def test_three_filenames_and_r2_shim_magic_are_insufficient(self):
        kernel, vmm, adapter = (self.root / name for name in ("Image", "crosvm", "adapter"))
        image = bytearray(4096)
        struct.pack_into("<QQ", image, 16, 8192, 10)
        image[56:60] = b"ARM\x64"
        image.extend(b"Linux version 6.1.128\0gb-ram-pool-v1: %u MiB exceeds half of RAM; using %u MiB")
        kernel.write_bytes(image)
        vmm.write_bytes(b"R2------DVMUVHSM\x04\0\0\0" + bytes(13215))
        adapter.write_bytes(b"runtime/bin/crosvm")
        args = pack.arguments(["--base-release", str(self.base), "--plan", "--with-4g-vm",
                               str(kernel), str(vmm), str(adapter)])
        with patch.object(pack, "elf", return_value=""), self.assertRaisesRegex(ValueError, "embedded shim"):
            pack.native_inputs(args)

    def test_refuses_existing_nested_and_dangling_outputs(self):
        existing = self.root / "empty"
        existing.mkdir()
        alias = self.root / "alias"
        alias.symlink_to(self.base, target_is_directory=True)
        dangling = self.root / "dangling"
        dangling.symlink_to(self.out)
        for path in (existing, self.base, dangling):
            self.rejected("already exists", "--plan", "--out", path)
        self.rejected("outside", "--out", alias / "nested" / "result", "--with-bluetooth")
        self.assertEqual(list(self.base.iterdir()), [])
        self.assertEqual(list(existing.iterdir()), [])

    def test_wrong_base_and_bad_elf(self):
        (self.base / "SHA256SUMS").write_text("0" * 64 + "  manifest.json\n")
        self.rejected("pinned Alpha 1 R2", "--plan")
        fake = self.root / "libvirglrenderer.so"
        fake.write_bytes(b"\x7fELF\x02\x01\x01" + bytes(9) + b"\x03\0\x3e\0")
        self.rejected("ELF64", "--plan", "--with-virglrenderer", fake)
        with fake.open("wb") as f:
            f.truncate(64 * pack.MIB + 1)
        self.rejected("exceeds", "--plan", "--with-virglrenderer", fake)

    def test_static_helpers_and_dynamic_vmm_are_not_interchangeable(self):
        path = self.root / "helper"
        data = bytearray(64)
        data[:7] = b"\x7fELF\x02\x01\x01"
        struct.pack_into("<HH", data, 16, 2, 183)
        path.write_bytes(data)
        loads = "LOAD 0x000000 0x200000 0x200000 0x100 0x100 R 0x10000\n"
        with patch.object(pack.shutil, "which", return_value="readelf"), \
                patch.object(pack, "output", return_value=loads) as readelf:
            for role in ("worker", "adapter"):
                self.assertEqual(pack.elf(path, data, role), loads)
            for role in ("VMM", "renderer"):
                with self.assertRaisesRegex(ValueError, "ELF64"):
                    pack.elf(path, data, role)
            readelf.return_value += "INTERP [Requesting program interpreter: /system/bin/linker64]\n"
            with self.assertRaisesRegex(ValueError, "static executable"):
                pack.elf(path, data, "adapter")
            struct.pack_into("<H", data, 16, 3)
            path.write_bytes(data)
            self.assertIn("linker64", pack.elf(path, data, "VMM"))
            self.assertIn("linker64", pack.elf(path, data, "adapter"))
            with self.assertRaisesRegex(ValueError, "static executable"):
                pack.elf(path, data, "worker")

    def test_renderer_requires_exports_dependencies_and_android_alignment(self):
        path = self.root / pack.RENDERER
        data = b"\x7fELF\x02\x01\x01" + bytes(9) + b"\x03\0\xb7\0" + bytes(44)
        path.write_bytes(data)
        info = "LOAD 0x000000 0x0 0x0 0x100 0x100 R E 0x4000\n(SONAME) [libvirglrenderer.so]\n"
        info += "".join(f"(NEEDED) [lib{n}.so]\n" for n in ("c", "dl", "log", "m"))
        info += "".join(f"FUNC GLOBAL DEFAULT 7 {name}\n" for name in sorted(pack.VIRGL_API))
        self.assertEqual(len(pack.VIRGL_API), 33)
        with patch.object(pack.shutil, "which", return_value="readelf"), \
                patch.object(pack, "output", return_value=info) as readelf:
            self.assertEqual(pack.elf(path, data, "renderer"), info)
            for original, replacement, reason in (
                    ("virgl_renderer_init", "unrelated_init", "missing virgl exports"),
                    ("liblog.so", "libextra.so", "dependencies"),
                    ("0x4000", "0x1000", "Android ELF layout")):
                with self.subTest(original=original), self.assertRaisesRegex(ValueError, reason):
                    readelf.return_value = info.replace(original, replacement)
                    pack.elf(path, data, "renderer")

    def test_bluetooth_rejects_an_additional_target(self):
        patches = self.root / "bluetooth"
        patches.mkdir()
        original = (pack.PATCH / "bluetooth/a2dp.patch").read_bytes()
        other = b"--- a/product/etc/other\n+++ b/product/etc/other\n@@ -1 +1 @@\n-old\n+new\n"
        (patches / "a2dp.patch").write_bytes(original + other)
        with patch.object(pack, "PATCH", self.root), self.assertRaisesRegex(ValueError, "unexpected Bluetooth"):
            pack.bluetooth_inputs()

    @unittest.skipUnless(sys.platform in ("linux", "darwin"), "host-specific atomic rename")
    def test_no_clobber_even_if_output_appears_during_build(self):
        stage = self.root / "stage"
        stage.mkdir()
        (stage / "manifest.json").write_bytes(b"staged")
        self.out.mkdir()
        with self.assertRaises(OSError):
            pack.publish(stage, self.out)
        self.assertTrue((stage / "manifest.json").is_file())
        self.assertEqual(list(self.out.iterdir()), [])
        self.out.rmdir()
        pack.publish(stage, self.out)
        self.assertFalse(stage.exists())
        self.assertEqual((self.out / "manifest.json").read_bytes(), b"staged")


def payload(name):
    data = bytearray(8192)
    if name in ("boot", "init_boot"):
        data[:8] = b"ANDROID!"
        struct.pack_into("<I", data, 20, 1584)
        struct.pack_into("<I", data, 40, 4)
        if name == "boot":
            struct.pack_into("<I", data, 8, 4096)
            data[44:1580] = b"gb_vm_pool_mib=2048".ljust(1536, b"\0")
    elif name == "vendor_boot":
        data[:8] = b"VNDRBOOT"
        struct.pack_into("<I", data, 8, 4)
    elif name == "vendor":
        data[1080:1082] = b"\x53\xef"
        struct.pack_into("<I", data, 1028, 2)
        struct.pack_into("<I", data, 1048, 2)
        struct.pack_into("<I", data, 1120, 0x42)
    else:
        data[1024:1028] = b"\xe2\xe1\xf5\xe0"
        data[1036] = 12
        struct.pack_into("<I", data, 1060, 2)
    return data


class Inspection(unittest.TestCase):
    """Miniature filesystem headers with real AOSP footers and signed parents."""

    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name)
        cls.base = cls.root / "release"
        cls.base.mkdir()
        keys = {}
        for bits in (2048, 4096):
            key = cls.root / f"test-{bits}.pem"
            subprocess.run(["openssl", "genrsa", "-out", str(key), str(bits)], check=True,
                           stderr=subprocess.PIPE)
            key.with_suffix(".pub").write_bytes(pack.avb.RSAPublicKey(str(key)).encode())
            keys[bits] = key
        assets = {}
        for name in (*pack.LEAVES, *pack.PARENTS):
            path = cls.root / (name + ".img")
            bits = 2048 if pack.signer(name) == "vbmeta_system" else 4096
            sign = ["--algorithm", f"SHA256_RSA{bits}", "--key", keys[bits]]
            if name in pack.PARENTS:
                cmd = ["make_vbmeta_image", "--output", path, "--padding_size", "65536", *sign]
                for child in pack.PARENTS[name]:
                    cmd.extend(["--include_descriptors_from_image", cls.root / (child + ".img")])
                if name == "vbmeta":
                    for child, location in pack.CHAIN.items():
                        pub = keys[2048 if child == "vbmeta_system" else 4096].with_suffix(".pub")
                        cmd.extend(["--chain_partition", f"{child}:{location}:{pub}"])
            else:
                path.write_bytes(payload(name))
                tree = pack.FILESYSTEMS[name] in ("EROFS", "ext4")
                cmd = ["add_hashtree_footer" if tree else "add_hash_footer", "--image", path,
                       "--partition_name", name, "--partition_size", "131072", "--salt", "ab" * 32,
                       "--hash_algorithm", "sha256"]
                if tree:
                    cmd.append("--do_not_generate_fec")
                if name == "boot":
                    cmd.extend(sign)
            subprocess.run(pack.avb_cmd(*cmd), check=True)
            assets[name] = pack.compress(path, cls.base / (name + ".img.gz"), path.stat().st_size)
        report = {"id": pack.R2_ID, "device": "TB710FU", "images": assets}
        (cls.base / "manifest.json").write_text(json.dumps(report))
        pack.write_ledger(cls.base / "IMAGES_SHA256SUMS",
                          {name + ".img": asset["image_sha256"] for name, asset in assets.items()})
        pack.write_ledger(cls.base / "SHA256SUMS", {p.name: pack.digest(p) for p in cls.base.iterdir()})
        cls.pin = pack.digest(cls.base / "SHA256SUMS")
        cls.assets = assets
        cls.keys = {"vbmeta": keys[4096], "vbmeta_system": keys[2048]}

    def test_plan_checks_nine_images_without_creating_output(self):
        out = self.root / "absent" / "out"
        before = {p.name: pack.digest(p) for p in self.base.iterdir()}
        for option in ("--plan", "--dry-run"):
            log = io.StringIO()
            with patch.object(pack, "R2_SUMS", self.pin), redirect_stdout(log):
                selected = ["--with-peripherals", "--with-bluetooth"] if option == "--plan" else []
                pack.main(["--base-release", str(self.base), "--out", str(out), option, *selected])
            if selected:
                self.assertIn("17ef:6271", log.getvalue())
                self.assertIn("a2dp, le-profiles, le-offload", log.getvalue())
            self.assertIn("Plan verified (9/9)", log.getvalue())
            self.assertIn("recovery@1", log.getvalue())
            self.assertIn("gb_vm_pool_mib=2048", log.getvalue())
            self.assertEqual(log.getvalue().count("AVBf->AVB0@"), 7)
            self.assertEqual(log.getvalue().count("bytes  EROFS "), 3)
            self.assertIn("ext4", log.getvalue())
            self.assertFalse(out.parent.exists())
        self.assertEqual(before, {p.name: pack.digest(p) for p in self.base.iterdir()})

    def test_signed_repack_replaces_leaf_digests_and_preserves_the_chain(self):
        # Keep the unit suite independent of Cargo and the Android SDK. Use real
        # avbtool throughout. Only the installer's second canonicalization is stubbed.
        run = pack.run
        canonical = []

        def run_tool(*args, **kwargs):
            if args[0] != "cargo":
                return run(*args, stdout=subprocess.DEVNULL, **kwargs)
            self.assertIn("template", args)
            path = args[args.index("--image") + 1]
            canonical.append(path.stem)
            args[args.index("--output") + 1].write_bytes(path.read_bytes())

        with tempfile.TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()):
            work = Path(tmp)
            images = pack.inspect(self.base, {"images": self.assets}, work)
            limits = {n: pack.payload_limit(images[n]) for n in pack.LEAVES}
            path = work / "system.img"
            data = bytearray(path.read_bytes())
            data[5000] ^= 1
            path.write_bytes(data)
            with patch.object(pack, "run", run_tool):
                pack.sign_images(work, images, self.keys, limits, {"system"})
            self.assertEqual(canonical, ["boot", "vbmeta", "vbmeta_system"])
            signed = {n: pack.read_signed(work / (n + ".img"), img) for n, img in images.items()}
            pack.validate_layout(signed, base=False)
            self.assertTrue(all(m.algorithm != "NONE" for m in signed.values()))
            self.assertNotEqual(images["system"].children["system"].root_digest,
                                signed["vbmeta_system"].children["system"].root_digest)
            self.assertEqual(images["vbmeta"].children["recovery"].encode(),
                             signed["vbmeta"].children["recovery"].encode())

    def test_wrong_signing_key_is_rejected(self):
        images = {n: pack.scan_archive(self.base / a["filename"], n, a) for n, a in self.assets.items()}
        args = pack.arguments(["--base-release", str(self.base), "--plan", "--root-key",
                               str(self.keys["vbmeta_system"])])
        with self.assertRaisesRegex(ValueError, "wrong development key"):
            pack.signing_keys(args, images)

    def test_descriptor_or_chain_mismatch_is_rejected(self):
        images = {n: pack.scan_archive(self.base / a["filename"], n, a) for n, a in self.assets.items()}
        root = images["vbmeta"]
        root.children["boot"].rollback_index_location = 2
        with self.assertRaisesRegex(ValueError, "chain locations"):
            pack.validate_layout(images, base=True)
        root.children["boot"].rollback_index_location = 3
        root.children["vendor"].root_digest = bytes(32)
        with self.assertRaisesRegex(ValueError, "descriptor differs"):
            pack.validate_layout(images, base=True)

    def test_overflow_hash_and_footer_tampering(self):
        a = self.assets["system"]
        path = self.base / a["filename"]
        for field, value, error in (("image_bytes", 126976, "exceeds partition"),
                                    ("image_bytes", 135168, "truncated"),
                                    ("sha256", "0" * 64, "compressed SHA"),
                                    ("image_sha256", "0" * 64, "raw SHA")):
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, error):
                pack.scan_archive(path, "system", {**a, field: value})
        raw = bytearray(gzip.decompress(path.read_bytes()))
        struct.pack_into(">Q", raw, len(raw) - 64 + 20, 4096)
        bad = self.root / "bad.gz"
        bad.write_bytes(gzip.compress(raw))
        with self.assertRaisesRegex(ValueError, "footer geometry"):
            pack.scan_archive(bad, "system", dict(a, sha256=pack.digest(bad), image_sha256=pack.sha(raw)))


class Packing(unittest.TestCase):
    def test_gzip_ignores_host_paths_and_timestamps(self):
        raw = bytes(payload("system"))
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "system.img"
            source.write_bytes(raw)
            archives = []
            for name, when in (("first.img.gz", 1), ("another file.img.gz", 2000000000)):
                os.utime(source, (when, when))
                dest = Path(tmp) / name
                metadata = pack.compress(source, dest, len(raw))
                self.assertEqual(metadata["image_sha256"], pack.sha(raw))
                self.assertEqual(metadata["sha256"], pack.digest(dest))
                archives.append(dest.read_bytes())
            self.assertEqual(archives[0], archives[1])
            self.assertEqual(gzip.decompress(archives[0]), raw)

    def test_repack_only_changes_kernel_length_and_one_pool_option(self):
        original = payload("boot")
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "boot.img"
            path.write_bytes(original)
            with self.assertRaisesRegex(ValueError, "exceeds"):
                pack.replace_kernel(path, bytes(4097), 8192)
            self.assertEqual(path.read_bytes(), original)
            pack.replace_kernel(path, b"K" * 4097, 12288)
            new = path.read_bytes()
            self.assertEqual(len(new), 12288)
            self.assertEqual(new[4096:8193], b"K" * 4097)
            self.assertEqual(new.count(b"gb_vm_pool_mib="), 1)
            self.assertIn(b"gb_vm_pool_mib=4096\0", new)
            self.assertEqual(new[12:44], original[12:44])
            self.assertEqual(new[1580:4096], original[1580:4096])
            with self.assertRaisesRegex(ValueError, "expected kernel-only"):
                pack.replace_kernel(path, b"K", 12288)

    def test_vendor_requires_ext4_features_and_correct_magic(self):
        data = payload("vendor")
        self.assertEqual(pack.filesystem(data), "ext4")
        struct.pack_into("<I", data, 1120, 2)
        with self.assertRaisesRegex(ValueError, "unknown filesystem"):
            pack.filesystem(data)

    def test_exact_partition_size_and_alignment(self):
        for actual in (0, 4096, 8191, 8193, 12288):
            with self.subTest(actual=actual), self.assertRaises(ValueError):
                pack.check_size("system", actual, 8192, exact=True)
        pack.check_size("system", 8192, 8192, exact=True)
        with self.assertRaisesRegex(ValueError, "exceeds"):
            pack.check_size("product", 8192, 4096)

    def test_overlay_preserves_binary_xattrs_and_rejects_lost_labels(self):
        attrs = {"security.selinux": list(b"u:object_r:crosvm_exec:s0\0"),
                 "security.capability": list(b"\x01\0\0\x02\0\0\x80" + bytes(13))}
        meta = dict(mode=stat.S_IFREG | 0o755, uid=0, gid=3013, mtime=0, mtime_nsec=0,
                    nlink=1, size=4, xattrs=attrs)
        entries = {"/": {"nid": 1, "metadata": dict(meta, mode=stat.S_IFDIR | 0o755)},
                   "/crosvm": {"nid": 2, "metadata": meta}}
        changes = {"/crosvm": b"replacement"}
        data, expected = pack.overlay(entries, changes)
        with tarfile.open(fileobj=io.BytesIO(data)) as t:
            item = t.getmember("crosvm")
            self.assertEqual((item.uid, item.gid, item.mode), (0, 3013, 0o755))
            for key, value in attrs.items():
                self.assertEqual(item.pax_headers["SCHILY.xattr." + key].encode("utf-8", "surrogateescape"),
                                 bytes(value))
        broken = {**entries, "/crosvm": {"nid": 3, "metadata": dict(expected["/crosvm"], xattrs={})}}
        with self.assertRaisesRegex(ValueError, "xattrs changed"):
            pack.check_tree(entries, expected, broken, changes)


if __name__ == "__main__":
    unittest.main()
