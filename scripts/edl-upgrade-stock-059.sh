#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
# TB710FU ROW Android OS images only. Never run QFIL, wl, vendor XML or patches.
# The original archive has NO plaintext rawprogram*.xml or patch*.xml.
# Rescue.cmd refers to rawprogram_unsparse0-half.xml, rawprogram1..5.xml,
# patch0..5.xml and --setactivepartition=1. Only opaque .x files are present
# (plus rawprogram_unsparse0.x). persist.img and userdata_1..10.img exist;
# their presence does not tell us what the factory commands would write.
set -euo pipefail
# shellcheck source-path=SCRIPTDIR
# shellcheck source=edl-backup-stock.sh
source "$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/edl-backup-stock.sh"

stock_upgrade() {
    cat <<'PYTHON'
import contextlib
import shlex
from types import SimpleNamespace
import xml.etree.ElementTree as ET

PACKAGE = "TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327"
ARCHIVE_SHA = "15eb3f960353991be91a1185cd0b51216c8d04941fe9d4be7b4a2c3483312a0c"
OPAQUE = (["rawprogram_unsparse0.x", "rawprogram_unsparse0-half.x"]
          + [f"rawprogram{n}.x" for n in range(1, 6)] + [f"patch{n}.x" for n in range(6)])
# SHA-256 of concatenated files in bytewise filename order. Inventory only.
OPAQUE_SHA = "5b03609bcb39237c5ff15c7eccde6db33d619eb84455c862de4e995c8065e4f1"
GPT_SHA = "4d80428d60c2667e2aff317d1e608b9b883eb962bcb14a33d45bd8e3baf5be3e"
BUILD_SHA = "79d72e19175cfe0a91f03a55f041b1a04e0c6b3fbd0b5c83f1330b21052e19bc"
# (GPT label, sector offset WITHIN partition, raw bytes, SHA-256).
# super_2..8 are disjoint linear extents, NOT consecutive file fragments.
# Offsets come from 059 super_1.img's LP table (512-byte sectors / 8).
# Write LP metadata after the extents, then commit the stock AVB images last.
PAYLOAD = {
    "super_2.img": ("super", 2048//8, 1576960, "2b421298b96fbc46979e7286819d6bd3967967a9f4b1725cb49c118384b09497"),
    "super_3.img": ("super", 6144//8, 3248455680, "4a0df1be40cd356b8aaa4df3b3838862a2e495bd1d9e026730d419d8088977fc"),
    "super_4.img": ("super", 6350848//8, 7731982336, "43a01eb5d304b612f6a4d59c1eea6de536b82aa4039d34563ee0300f5fe9875b"),
    "super_5.img": ("super", 21452800//8, 12201984, "388ecb8469de9fc10e2c6fcfedc044370b7da046f6757078dc5fa193b4be7f65"),
    "super_6.img": ("super", 21477376//8, 645853184, "43ed86457498c14aff921249e46b38f097cf57d4db56ac93a40c0b7ccc2ed258"),
    "super_7.img": ("super", 22738944//8, 1885253632, "47bf8aa40610bbc54207b5879b1fb1481d04357bbdb292f4956793a21ced18fa"),
    "super_8.img": ("super", 26421248//8, 105660416, "03f8d49c75aca3bf10d6f8f7d0c6ec97894764768736382b6f01344a0dcf9db3"),
    "super_1.img": ("super", 0, 405504, "c1cbd166fa2410720915ffb81a2b00e5aca70e5425055c4fe77e15511ca8eaf9"),
    "boot.img": ("boot_a", 0, 100663296, "d0c85944526335268ad3929d56d92da2d15acbdff27ee25a793a994a5497694b"),
    "init_boot.img": ("init_boot_a", 0, 8388608, "57855296ae5242acff8a20f23890104bdfd75219566c59b18e28f7461861f251"),
    "vendor_boot.img": ("vendor_boot_a", 0, 100663296, "1368cbc61a2a3e9627e5ec9187b7d2d1393dad70cfc73a5622a6f59b5d75c6ae"),
    "dtbo.img": ("dtbo_a", 0, 25165824, "e227fc8da6771c3e057bd3240af393d3288e4a2f72e01beace677100931b3e7f"),
    "recovery.img": ("recovery_a", 0, 104857600, "2a4603e31727c677c6b14b9f0eeca444daa147dcba287ada4154053f43417714"),
    "pvmfw.img": ("pvmfw_a", 0, 1048576, "fb6eb31d366947b077f45de93802429b76aa2dfd8406856a42fd2d5d1fc2b965"),
    "vbmeta_system.img": ("vbmeta_system_a", 0, 4096, "168273cee0f100eafd796c407ead7842883afff521e52679b7b6df78a450334e"),
    "vbmeta.img": ("vbmeta_a", 0, 8192, "a868be24dab474f21f95dd9d0a0d85800823c50543c42727bbca4f15b1d129fe"),
}
SMALL = set(GPT_FILES + OPAQUE + [LOADER, "build.prop", "super_1.img"])
PROTECTED = ("persist", "vm-persist", "fsg", "modemst1", "modemst2", "fsc", "modem_a", "modem_b",
             "cdt", "ddr", "metadata", "userdata")


def ranges():
    plan = {}
    for name, (label, offset, size, _) in PAYLOAD.items():
        require(label in RECOVERY and label not in PROTECTED and (label == "super" or label.endswith("_a")),
                f"forbidden partition: {label}")
        lun, base, limit = RECOVERY[label]
        count, rest = divmod(size, SECTOR)
        require(lun in (0, 4) and not rest and count > 0 and 0 <= offset <= limit - count,
                f"invalid range for {name}")
        plan[name] = (lun, base + offset, count)
    spans = sorted(plan.values())
    require(all(l != r or s + n <= t for (l, s, n), (r, t, _) in zip(spans, spans[1:])),
            "overlapping stock write ranges")
    return plan


def audit_xml(name, data):
    # Extracted folders may include additional plaintext control files. Never
    # interpret expressions or forward XML. Only allow inert entries or exact
    # duplicates of the fixed writes. No erases, disk patches or GPT commands.
    text = data.decode("utf-8-sig")
    require("<!DOCTYPE" not in text and "<!ENTITY" not in text and "\0" not in text,
            f"{name}: XML declaration or encoding rejected")
    root = ET.fromstring(text)
    require(root.tag in ("data", "patches") and not root.attrib, f"{name}: invalid XML root")
    plan = ranges()
    for node in root:
        a = node.attrib
        label, file = a.get("label", ""), a.get("filename")
        require(not len(node) and node.tag == "program" and root.tag == "data",
                f"{name}: forbidden {node.tag} {label} {file}")
        require(a.keys() <= {"SECTOR_SIZE_IN_BYTES", "file_sector_offset", "filename", "label",
                             "num_partition_sectors", "physical_partition_number", "readbackverify",
                             "size_in_KB", "sparse", "start_byte_hex", "start_sector", "partofsingleimage"},
                f"{name}: unknown program attributes")
        if file == "":
            continue  # A QFIL placeholder has no input and is never executed.
        require(file in plan and label == PAYLOAD[file][0], f"{name}: prohibited write {label} <- {file}")
        fields = ("physical_partition_number", "start_sector", "num_partition_sectors")
        require(tuple(a.get(k) for k in fields) == tuple(map(str, plan[file]))
                and a.get("SECTOR_SIZE_IN_BYTES") == "4096" and a.get("file_sector_offset", "0") == "0"
                and a.get("sparse", "false").lower() == "false", f"{name}: unsafe range for {label}")


def firmware(path):
    require(not path.is_symlink(), "firmware path must not be a symlink")
    if path.is_dir():
        binary = set()
        for item in path.rglob("*"):
            require(not item.is_symlink(), f"symlink in firmware: {item}")
            if re.fullmatch(r"(?:rawprogram|patch).*\.x", item.name, re.I):
                binary.add(item)
            if re.fullmatch(r"(?:rawprogram|patch).*\.xml", item.name, re.I):
                require(regular(item) <= 2**20, f"oversized XML: {item}")
                audit_xml(item, item.read_bytes())
                print(f"Audited and excluded {item.name}")
        folder = path / PACKAGE if (path / PACKAGE).is_dir() else path
        folder = folder / "image" if (folder / "image").is_dir() else folder
        require(binary == {folder / n for n in OPAQUE}, "unexpected or incomplete 059 .x inventory")
        sizes = {n: regular(folder / n) for n in SMALL | PAYLOAD.keys()}
        path = folder
    else:
        require(sha(path) == ARCHIVE_SHA, "059 archive SHA-256 mismatch")
        print(f"059 archive SHA-256 {ARCHIVE_SHA}", flush=True)
        listing = subprocess.check_output(["7zz", "l", "-ba", "-slt", str(path)], text=True)
        sizes = {}
        for filename, size in re.findall(r"^Path = (.+)\nSize = (\d+)$", listing, re.M):
            name = filename.rsplit("/", 1)[-1]
            require(not re.fullmatch(r"(?:rawprogram|patch).*\.xml", name, re.I),
                    f"unexpected XML in pinned archive: {filename}")
            if filename.startswith(PACKAGE + "/image/"):
                require(filename == PACKAGE + "/image/" + name and name not in sizes, "ambiguous archive")
                sizes[name] = int(size)
        require({n for n in sizes if re.fullmatch(r"(?:rawprogram|patch).*\.x", n, re.I)} == set(OPAQUE),
                "unexpected or incomplete 059 .x inventory")
    require(all(sizes.get(f) == row[2] for f, row in PAYLOAD.items()), "missing or wrong-size 059 payload")
    require(all(0 < sizes.get(n, 0) <= 2**21 for n in SMALL), "missing or oversized 059 metadata")
    return path, sizes


def stream_files(package, wanted, consume):
    path, sizes = package
    # The pinned solid 7z emits selected files in archive order. Read exactly
    # each length and only ever create our own fixed filenames.
    if path.is_dir():
        for name in sorted(wanted):
            with (path / name).open("rb") as f:
                consume(name, f, sizes[name])
                require(not f.read(1), f"{name} grew during verification")
        return
    order = [name for name in sizes if name in wanted]
    cmd = ["7zz", "e", "-so", "-spd", str(path)] + [f"{PACKAGE}/image/{name}" for name in order]
    with subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE) as proc:
        try:
            for name in order:
                consume(name, proc.stdout, sizes[name])
            require(not proc.stdout.read(1) and proc.wait() == 0, "7zz extraction failed")
        finally:
            if proc.poll() is None:
                proc.kill()


def metadata(package):
    data = {}
    def read(name, f, size):
        data[name] = f.read(size)
        require(len(data[name]) == size, f"short 059 metadata: {name}")
    stream_files(package, SMALL, read)
    for names, pin in ((OPAQUE, OPAQUE_SHA), (GPT_FILES, GPT_SHA), ([LOADER], LOADER_SHA),
                       (["build.prop"], BUILD_SHA), (["super_1.img"], PAYLOAD["super_1.img"][3])):
        require(hashlib.sha256(b"".join(data[n] for n in sorted(names))).hexdigest() == pin,
                f"059 SHA-256 mismatch: {names[0]} group")
    print("059 contains 7 binary rawprogram*.x + 6 patch*.x, no factory XML. "
          "Group SHA-256 verified. Factory write behavior UNKNOWN. All excluded.")
    # Confirm the pinned LP table still agrees with every split image range.
    prefix = data["super_1.img"]
    for i in range(7):
        length, kind, start, device = struct.unpack_from("<QIQI", prefix, 12288 + 256 + 728 + 24*i)
        _, offset, size, _ = PAYLOAD[f"super_{i+2}.img"]
        require(kind == device == 0 and start * 512 == offset * SECTOR and length * 512 == size,
                "stock LP extent mismatch")
    for name, (lun, start, count) in RECOVERY.items():
        table = data[f"gpt_main{lun}.bin"][2*SECTOR:]
        entries = [table[i:i+128] for i in range(0, len(table), 128)]
        entries = [e for e in entries if e[56:].decode("utf-16le").rstrip("\0") == name]
        require(len(entries) == 1 and struct.unpack_from("<QQ", entries[0], 32) == (start, start+count-1),
                f"059 GPT disagrees for {name}")


def blocks(stream, size):
    while size:
        count = min(CHUNK, size)
        data = stream.read(count)
        require(len(data) == count, "short input image")
        yield data
        size -= count


def checked_image(stream, size, expected, name, output=None):
    digest, hashes = hashlib.sha256(), []
    for block in blocks(stream, size):
        digest.update(block)
        hashes.append(hashlib.sha256(block).hexdigest())
        if output:
            output.write(block)
    require(digest.hexdigest() == expected, f"SHA-256 mismatch: {name}")
    return hashes


def check_payloads(package, stage=None):
    verified = {}
    def check(name, stream, size):
        target = (stage / name).open("xb") if stage else contextlib.nullcontext()
        with target as out:
            verified[name] = checked_image(stream, size, PAYLOAD[name][3], name, out)
            if out:
                out.flush()
                os.fsync(out.fileno())
    stream_files(package, PAYLOAD, check)
    require(verified.keys() == PAYLOAD.keys(), "incomplete 059 staging")
    return verified


def _verify_lp_slot(slot_bytes, label, parse_extents=False):
    require(struct.unpack_from("<4sHHI", slot_bytes) == (b"0PLA", 10, 2, 256)
            and struct.unpack_from("<I", slot_bytes, 128)[0] & ~1 == 0,
            f"unsupported 025 LP header ({label})")
    length = struct.unpack_from("<I", slot_bytes, 44)[0]
    require(256 + length <= len(slot_bytes)
            and hashlib.sha256(slot_bytes[:12] + bytes(32) + slot_bytes[44:256]).digest() == slot_bytes[12:44]
            and hashlib.sha256(slot_bytes[256:256+length]).digest() == slot_bytes[48:80],
            f"bad LP header or tables SHA-256 ({label})")
    p_off, p_cnt, p_sz = struct.unpack_from("<III", slot_bytes, 80)
    require(p_sz == 52 and 0 < p_cnt <= 128 and p_off + p_cnt * p_sz <= length,
            f"invalid 025 LP partition table ({label})")
    e_off, e_cnt, e_sz = struct.unpack_from("<III", slot_bytes, 92)
    if parse_extents:
        require(e_sz == 24 and e_off + e_cnt * e_sz <= length,
                f"invalid 025 LP extent table ({label})")
    parts = {}
    for i in range(p_cnt):
        raw_name, flags, first_ext, num_ext = struct.unpack_from("<36sIII", slot_bytes, 256 + p_off + i * p_sz)
        name = raw_name.split(b"\0", 1)[0].decode("ascii")
        if parse_extents:
            require(first_ext + num_ext <= e_cnt, f"invalid LP extent index for {name}")
            exts = [struct.unpack_from("<QIQI", slot_bytes, 256 + e_off + (first_ext + j) * e_sz)
                    for j in range(num_ext)]
        else:
            exts = num_ext
        parts[name] = (flags, exts)
    return parts


def check_source_lp(path, allow_merged_ota=False):
    # A factory super prefix replaces all LP metadata copies. By default reject
    # any differing slots or snapshots. With --allow-merged-ota-super, allow
    # post-OTA A/B super layouts ONLY when every slot's primary==backup copy is
    # intact, OVERLAYS_ACTIVE==0, and every active slot-A -cow partition proves
    # 100% completion (num_merge_ops == target 4KiB block count) in its COW header.
    with path.open("rb") as f:
        data = f.read(405504)
    require(len(data) == 405504 and data[4096:4148] == data[8192:8244]
            and struct.unpack_from("<II", data, 4096) == (0x616C4467, 52)
            and struct.unpack_from("<III", data, 4096+40) == (65536, 3, SECTOR),
            "unsupported 025 LP geometry")
    geometry = data[4096:4148]
    require(hashlib.sha256(geometry[:8] + bytes(32) + geometry[40:]).digest() == geometry[8:40],
            "bad LP geometry SHA-256")
    primary = data[12288:12288+65536]
    if not allow_merged_ota:
        require(data[12288:] == primary * 6, "025 LP copies differ, possible OTA in progress")
        parts = _verify_lp_slot(primary, "slot 0", parse_extents=False)
        for name, (flags, num_ext) in parts.items():
            require(flags == 1 and (name.endswith("_a") or num_ext == 0),
                    "025 has snapshots or nonempty logical partitions outside slot A")
        return
    # Paired primary==backup check across all 3 metadata slots.
    slot_parts = []
    for slot_idx in range(3):
        p_off = 12288 + slot_idx * 65536
        b_off = 12288 + (3 + slot_idx) * 65536
        slot_p = data[p_off:p_off + 65536]
        slot_b = data[b_off:b_off + 65536]
        require(slot_p == slot_b, f"025 LP primary != backup on slot {slot_idx}")
        slot_parts.append(_verify_lp_slot(slot_p, f"slot {slot_idx}", parse_extents=True))
    active = slot_parts[0]
    with path.open("rb") as f:
        for name, (_flags, exts) in active.items():
            if not name.endswith("-cow") or not exts:
                continue
            target_name = name[:-4]
            require(target_name in active and active[target_name][1],
                    f"orphan COW partition in slot 0: {name}")
            target_sectors = sum(ext[0] for ext in active[target_name][1])
            require((target_sectors * 512) % SECTOR == 0, f"unaligned target partition: {target_name}")
            target_blocks = (target_sectors * 512) // SECTOR
            cow_length, cow_kind, cow_start_512, cow_dev = exts[0]
            require(cow_kind == 0 and cow_dev == 0 and cow_length >= 8, f"unsupported COW extent: {name}")
            f.seek(cow_start_512 * 512)
            hdr = f.read(38)
            require(len(hdr) == 38, f"truncated COW header: {name}")
            magic, major, _minor, hdr_sz, _ftr_sz, _op_sz, blk_sz, _cluster, merge_ops, _buf = (
                struct.unpack_from("<QHHHHHIIQI", hdr)
            )
            require(magic == 0x436F77634F572121 and major in (2, 3) and hdr_sz >= 38 and blk_sz == SECTOR,
                    f"unrecognized COW header in {name}")
            require(merge_ops == target_blocks,
                    f"incomplete Virtual A/B merge in {name}: {merge_ops}/{target_blocks} blocks")
            print(f"Verified 100% merged residual COW {name}: {merge_ops}/{target_blocks} blocks", flush=True)


def avb_info(path):
    # Compare stock public keys and rollback indices, never change either.
    with path.open("rb") as f:
        header = f.read(256)
        base = 0
        if header[:4] != b"AVB0":
            f.seek(-64, os.SEEK_END)
            footer = f.read(64)
            require(footer[:4] == b"AVBf", f"missing AVB footer in {path.name}")
            base = struct.unpack_from(">Q", footer, 20)[0]
            f.seek(base)
            header = f.read(256)
        require(header[:4] == b"AVB0", f"missing AVB header in {path.name}")
        auth, aux = struct.unpack_from(">QQ", header, 12)
        offset, size = struct.unpack_from(">QQ", header, 64)
        index, flags, location = struct.unpack_from(">QII", header, 112)
        require(flags == 0 and 0 < size <= 4096 and offset + size <= aux,
                f"invalid stock AVB parameters in {path.name}")
        f.seek(base + 256 + auth + offset)
        key = f.read(size)
        require(len(key) == size, f"truncated AVB key in {path.name}")
        return (location, key), index


def check_layout(tables):
    layout, slot = parse_gpts(tables)
    require(slot == "a" and layout["xbl_a"][0] == 1 and layout["xbl_b"][0] == 2
            and all(layout.get(n) == expected for n, expected in RECOVERY.items()),
            "025 GPT must match the 059 recovery layout with slot A active and xbl_a on LUN 1")


def native_backup(folder, serial):
    require(regular(folder / MANIFEST) <= 65536, "oversized backup manifest")
    info = json.loads((folder / MANIFEST).read_bytes())
    hashes = info["hashes"]
    require(info["schema"] == 1 and info["build"] == SOURCE and info["slot"] == "a"
            and info["loader_sha256"] == LOADER_SHA and info["client"] == CLIENT
            and set(hashes) == set(FILES) and (folder / "SHA256SUMS").read_bytes() == sums(hashes),
            "incomplete or inconsistent slot-A 025 backup")
    require(serial is None or serial == info["identity"]["serial"], "--serial differs from backup UFS")
    tables = {}
    for name in GPT_FILES:
        require(regular(folder / name) <= 6 * SECTOR and sha(folder / name) == hashes[name],
                f"backup GPT SHA-256 mismatch: {name}")
        tables[name] = (folder / name).read_bytes()
    check_layout(tables)
    return SimpleNamespace(identity=info["identity"], tables=tables, hashes=hashes, suffix=".img")


def flat_backup(folder, serial):
    # The first MacBook capture used 'edl r' and 'shasum -a 256 *.bin'.
    # Never infer a device identity from its directory name or a text GPT.
    # Require an explicit serial, both live GPTs and every device digest.
    require(serial and serial != "0" and re.fullmatch(r"[a-zA-Z0-9_-]{1,64}", serial),
            "flat .bin backups require --serial UFS_SERIAL from the original probe")
    hashes = {}
    for line in (folder / "SHA256SUMS").read_text(encoding="ascii").splitlines():
        match = re.fullmatch(r"([a-fA-F0-9]{64}) [ *](?:\./)?([a-z0-9_]+\.bin)", line)
        require(match and match[2] not in hashes, "invalid or duplicate flat SHA256SUMS entry")
        hashes[match[2]] = match[1].lower()
    required = {name + ".bin" for name in RECOVERY}
    extra = {"modemst1.bin", "modemst2.bin", "fsg.bin", "fsc.bin"}
    require(required <= hashes.keys(), f"missing flat backup checksums: {sorted(required - hashes.keys())}")
    require(hashes.keys() <= required | extra and
            {p.name for p in folder.iterdir() if p.suffix in (".bin", ".img")} == hashes.keys(),
            "ambiguous, incomplete or unexpected flat stock backup")
    for name in extra & hashes.keys():
        require(sha(folder / name) == hashes[name], f"backup SHA-256 mismatch: {name}")
    print("Flat backup: supplied UFS serial, live GPT and full live digest checks required before writes.")
    return SimpleNamespace(identity={"serial": serial}, tables=None, hashes=hashes, suffix=".bin")


def check_backup(folder, serial, allow_merged_ota=False):
    require(folder.is_dir() and not folder.is_symlink(), "expected a private 025 backup directory")
    require(regular(folder / "SHA256SUMS") <= 65536, "oversized backup SHA256SUMS")
    record = native_backup(folder, serial) if os.path.lexists(folder / MANIFEST) else flat_backup(folder, serial)
    record.checks = {}
    record.images = {name: folder / (name + record.suffix) for name in RECOVERY}
    for name, (_, _, sectors) in RECOVERY.items():
        path = record.images[name]
        require(regular(path) == sectors * SECTOR, f"wrong backup size: {path.name}")
        print(f"Verify backup {path.name}", flush=True)
        with path.open("rb") as f:
            record.checks[name] = checked_image(f, sectors * SECTOR, record.hashes[path.name], path.name)
    require(stock_build(record.images["vbmeta_system_a"].read_bytes()) == SOURCE,
            "expected Lenovo TB710FU stock 025")
    check_source_lp(record.images["super"], allow_merged_ota=allow_merged_ota)
    return record


def verify_original(fh, checks, names):
    for name in names:
        lun, start, sectors = RECOVERY[name]
        print(f"Compare live {name} against the 025 backup", flush=True)
        for i, offset in enumerate(range(0, sectors, CHUNK // SECTOR)):
            count = min(CHUNK // SECTOR, sectors - offset)
            actual = timed(300, bridge.digest, fh, lun, start + offset, count)
            require(actual == checks[name][i], f"live {name} differs from the backup")


def flash(fh, ident, backup, stage, verified):
    require(ident["serial"] == backup.identity["serial"]
            and (backup.tables is None or ident == backup.identity), "wrong UFS device for this backup")
    tables = read_gpts(fh)
    require(backup.tables is None or tables == backup.tables, "live GPT differs from 025 backup")
    check_layout(tables)
    require(fh.cfg.MaxPayloadSizeToTargetInBytes > 0 and fh.cfg.MaxPayloadSizeToTargetInBytes % SECTOR == 0,
            "unaligned Firehose payload size")
    supported = {cmd.lower() for cmd in fh.supported_functions}
    require({"program", "setbootablestoragedrive"} <= supported, "loader lacks program or boot LUN support")
    # Compare ALL originals and validate the complete plan before the first write.
    plan = ranges()
    verify_original(fh, backup.checks, RECOVERY)
    require(timed(60, bridge.storage_identity, fh) == ident, "UFS identity changed")
    print("Starting writes. If interrupted or a check fails, stay in EDL. Do not reboot.", flush=True)
    for name, (lun, start, count) in plan.items():
        with (stage / name).open("rb") as f:
            for i, data in enumerate(blocks(f, count * SECTOR)):
                sector = start + i * (CHUNK // SECTOR)
                expected_hash = verified[name][i]
                require(hashlib.sha256(data).hexdigest() == expected_hash, f"staged input changed: {name}")
                print(f"Program + verify {name} LUN {lun} sector {sector}", flush=True)
                # Send only these exact bytes. No sparse expansion, filename
                # lookup, XML parsing, erase, patch, GPT or module write hooks.
                ok = timed(300, fh.cmd_program_buffer, lun, sector, data, display=False)
                require(ok, f"program failed: {name}")
                actual = timed(300, bridge.digest, fh, lun, sector, len(data) // SECTOR)
                require(actual == expected_hash, f"post-write SHA-256 mismatch: {name}")
    verify_original(fh, backup.checks, ["persist"])
    require(timed(60, bridge.storage_identity, fh) == ident and read_gpts(fh) == tables,
            "identity or GPT changed after programming")
    # UFS boot LUN and Android slot flags are different. Keep the verified A
    # GPT flags and issue only Lenovo Rescue.cmd's boot LUN selection.
    require(timed(60, fh.cmd_setbootablestoragedrive, 1), "boot LUN 1 was not acknowledged")


def confirm(fd=3):
    require(os.isatty(fd), "--execute requires an interactive terminal, no pipes")
    with os.fdopen(os.dup(fd), "r", encoding="utf-8") as terminal:
        print("Type UPGRADE 059 to overwrite the listed OS ranges: ", end="", flush=True)
        require(terminal.readline() == "UPGRADE 059\n", "confirmation did not match")


def next_steps(host):
    capture = shlex.join([str(SCRIPTS / "capture-stock-baseline.sh"), "-s", "ADB_SERIAL",
                          "--out", str(ASSETS / "captures/stock-059")])
    probe = shlex.join([str(SCRIPTS / "install/install.sh"), "probe", "--edl-client", host["client"],
                        "--python", sys.executable, "--loader", host["loader"], "--libusb", host["libusb"]])
    print(f"""
After all device SHA-256 checks and boot LUN 1 ACK, boot stock normally.
Do not reset after an error. A successful write does not prove a successful boot.
1. Let stock finish first boot. Authorize USB debugging, then run:
   adb devices -l
   adb -s ADB_SERIAL shell getprop ro.build.fingerprint
   adb -s ADB_SERIAL shell getprop ro.boot.slot_suffix
2. STOP unless the fingerprint is Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/{TARGET}:user/release-keys
   and the slot is exactly _a. Replace ADB_SERIAL with the authorized device ID.
3. {capture}
   Review summary.txt and resolve any capture gaps before proceeding.
4. Return to EDL, back up 059 separately and run gb-installer as in releases/alpha1/INSTALL.md:
   {probe}
""")


def main():
    p = arguments("edl-upgrade-stock-059.sh", f"TB710FU {SOURCE} -> {TARGET}, Android OS only. "
                  "Requires active A. Preserves bootloader, radio, calibration, EFS and data. "
                  "Back up personal files separately. No automatic reboot.")
    p.add_argument("--firmware", "--archive", "--stock", type=Path,
                   default=STOCK / (PACKAGE + ".7z"), help="verified 059 .7z or extracted image directory")
    p.add_argument("--backup", type=Path, help="intact 025 backup (required to execute)")
    p.add_argument("--serial", help="original UFS serial, required for a flat .bin backup with SHA256SUMS")
    p.add_argument("--allow-merged-ota-super", action="store_true",
                   help="accept post-OTA A/B super layouts when every slot's primary==backup is intact, "
                        "OVERLAYS_ACTIVE==0, and every slot-A -cow header proves 100%% merge completion")
    args = p.parse_args(sys.argv[3:])
    require(args.serial is None or args.backup, "--serial requires --backup DIR")
    if args.execute:
        require(args.backup, "--execute requires --backup DIR from edl-backup-stock.sh")
        require(os.isatty(3), "--execute requires an interactive terminal, no pipes")
        awake()
    print(f"{'EXECUTE requested' if args.execute else 'DRY RUN (no USB)'}: {SOURCE} -> {TARGET}", flush=True)
    package = firmware(args.firmware.absolute())
    metadata(package)
    if package[0].is_dir():
        check_payloads(package)
        args.loader = args.loader or package[0] / LOADER
    host = preflight(args)
    print("Allowlisted Android OS writes only. Original bootloader and radio firmware stay installed.")
    for name, (lun, start, count) in ranges().items():
        print(f"  LUN {lun}  {PAYLOAD[name][0]:18} [{start}, {start+count}) <- {name}")
    print("PROTECTED: " + ", ".join(PROTECTED) + ", all other partitions, GPT and physical slot B.")
    print("Requires already-active A. Set UFS boot LUN 1 only after every write verifies.")
    print("Back up personal data separately. Changed pvmfw or rollback indices can prevent restoring 025.")
    if args.backup:
        backup = check_backup(args.backup.absolute(), args.serial, allow_merged_ota=args.allow_merged_ota_super)
        print("Verified 025 files. Expected UFS serial", backup.identity["serial"])
    if not args.execute:
        print("To proceed, supply --backup DIR --execute and type UPGRADE 059 at the terminal.")
        next_steps(host)
        return
    with tempfile.TemporaryDirectory(prefix="tb710fu-059-") as tmp:
        work = Path(tmp)
        needed = sum(row[2] for row in PAYLOAD.values())
        require(shutil.disk_usage(work).free > needed + (256 << 20), f"need {needed:,} bytes plus headroom in TMPDIR")
        confirm()
        print("Staging and hashing only the 16 allowlisted files before USB access...", flush=True)
        verified = check_payloads(package, work)
        for name in ("boot", "recovery", "vbmeta", "vbmeta_system"):
            key, index = avb_info(backup.images[name + "_a"])
            newkey, newindex = avb_info(work / (name + ".img"))
            require(newkey == key and newindex >= index, f"AVB key or rollback incompatibility: {name}")
        session(host, work, lambda fh, ident: flash(fh, ident, backup, work, verified))
    print("All programmed ranges verified. Boot LUN 1 acknowledged. Tablet remains in EDL.")
    next_steps(host)
PYTHON
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    stock_launch stock_upgrade "$@"
fi
