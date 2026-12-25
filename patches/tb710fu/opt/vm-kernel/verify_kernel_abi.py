#!/usr/bin/env python3
"""TB710FU 4 GiB / Teardown-Drain Kernel Vendor-Module ABI Verification Gate.

Verifies an uncompressed ARM64 kernel Image (or Android boot.img v4) against:
  1. ARM64 Image header geometry (magic, little-endian 4 KiB pages, size)
  2. Exact UTS_RELEASE, vermagic, and AOSP Clang 17.0.2 r487747c banner
  3. Embedded IKCFG_ST .config ABI/security/feature invariants
  4. Built-in X.509 module trust certificate (system_certificate_list)
  5. All 3,267 vmlinux __ksymtab/__kcrctab symbols & CRCs required by Stock 059
     (system_dlkm 60 + vendor_dlkm 285 + vendor_boot 304 = 649 .ko / 453 unique)
  6. All 186 vmlinux-exported KCFI prologue type IDs (catches Clang 16/17 drift)
  7. Optional 4 GiB (--require-4g) and teardown-drain (--require-teardown-drain)
     kernel markers, plus optional live .ko directory scan (--ko-dir)

Zero external dependencies (Python 3.9+ stdlib only).
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import re
import struct
import sys
from pathlib import Path
from typing import Dict, List, Optional, Tuple


DEFAULT_BASELINE = Path(__file__).resolve().with_name("r2-abi-baseline.json")


def load_image_bytes(path: Path) -> Tuple[bytes, str]:
    raw = path.read_bytes()
    if raw[:8] == b"ANDROID!":
        kernel_size, _, _, _ = struct.unpack_from("<4I", raw, 8)
        hdr_ver = struct.unpack_from("<I", raw, 40)[0]
        if hdr_ver != 4:
            raise ValueError(f"Unsupported Android boot header version: {hdr_ver}")
        return raw[4096 : 4096 + kernel_size], "boot.img(v4)"
    return raw, "Image"


def extract_ikcfg(data: bytes) -> Dict[str, str]:
    st = data.find(b"IKCFG_ST")
    if st < 0:
        raise ValueError("IKCFG_ST marker not found (CONFIG_IKCONFIG missing)")
    ed = data.find(b"IKCFG_ED", st + 8)
    if ed < 0:
        raise ValueError("IKCFG_ED marker not found")
    cfg_text = gzip.decompress(data[st + 8 : ed]).decode("utf-8", errors="replace")
    cfg: Dict[str, str] = {}
    for line in cfg_text.splitlines():
        if line.startswith("CONFIG_") and "=" in line:
            k, v = line.split("=", 1)
            cfg[k] = v
        elif line.startswith("# CONFIG_") and line.endswith(" is not set"):
            k = line[2 : -len(" is not set")]
            cfg[k] = "n"
    return cfg


def parse_kallsyms_and_ksymtab(data: bytes):
    """Parse Linux 6.1 ARM64 CONFIG_KALLSYMS_BASE_RELATIVE tables + __ksymtab/__kcrctab."""
    needle = b"".join(bytes([c, 0]) for c in range(ord("0"), ord("9") + 1))
    pos = 0
    tok_table_off = None
    tokens = None
    while True:
        idx = data.find(needle, pos)
        if idx == -1:
            break
        end = idx
        try:
            for _ in range(256 - 48):
                end = data.index(b"\x00", end) + 1
        except ValueError:
            break
        for align in (8, 4):
            ti_off = (end + align - 1) // align * align
            if ti_off + 512 > len(data):
                continue
            idxs = struct.unpack_from("<256H", data, ti_off)
            if idxs[0] == 0 and all(idxs[i] < idxs[i + 1] for i in range(255)):
                tstart = idx - idxs[48]
                if tstart >= 0:
                    toks = []
                    ok = True
                    for i in range(256):
                        s_off = tstart + idxs[i]
                        s_end = data.index(b"\x00", s_off)
                        if i < 255 and s_end + 1 != tstart + idxs[i + 1]:
                            ok = False
                            break
                        toks.append(data[s_off:s_end].decode("ascii", errors="replace"))
                    if ok and toks[ord("0")] == "0" and toks[ord("a")] == "a":
                        tok_table_off = tstart
                        tokens = toks
                        break
        if tokens is not None:
            break
        pos = idx + 1
    if tokens is None or tok_table_off is None:
        raise ValueError("Could not locate kallsyms_token_table in kernel Image")

    # Locate kallsyms_markers before kallsyms_seqs_of_names (< 2 MiB before token_table)
    search_lo = max(0, tok_table_off - 2_000_000)
    markers_off = None
    markers = None
    for off in range(tok_table_off - 64, search_lo, -8):
        if struct.unpack_from("<I", data, off)[0] != 0:
            continue
        vals = struct.unpack_from("<32I", data, off)
        if vals[0] == 0 and all(1000 <= vals[i + 1] - vals[i] <= 12000 for i in range(31)):
            m = [0]
            p = off + 4
            while p + 4 <= tok_table_off:
                v = struct.unpack_from("<I", data, p)[0]
                if v > m[-1] and v - m[-1] <= 16000:
                    m.append(v)
                    p += 4
                else:
                    break
            if len(m) >= 150:
                seqs_off = (p + 7) & ~7
                approx_n = (tok_table_off - seqs_off) // 3
                if (len(m) - 1) * 256 <= approx_n <= len(m) * 256 + 32:
                    markers_off = off
                    markers = m
                    break
    if markers is None or markers_off is None:
        raise ValueError("Could not locate kallsyms_markers in kernel Image")

    # Locate kallsyms_names before markers_off
    approx_names = markers_off - markers[-1]
    names_off = None
    for cand in range(max(0, approx_names - 24576) & ~7, approx_names + 8, 8):
        cur = cand
        ok = True
        for _ in range(256):
            if cur >= markers_off:
                ok = False
                break
            ln = data[cur]
            cur += 1
            if ln & 0x80:
                ln = (ln & 0x7F) | (data[cur] << 7)
                cur += 1
            cur += ln
        if ok and cur - cand == markers[1]:
            for _ in range(256):
                ln = data[cur]
                cur += 1
                if ln & 0x80:
                    ln = (ln & 0x7F) | (data[cur] << 7)
                    cur += 1
                cur += ln
            if cur - cand == markers[2]:
                names_off = cand
                break
    if names_off is None:
        raise ValueError("Could not locate kallsyms_names in kernel Image")

    lo_n = (len(markers) - 1) * 256 + 1
    hi_n = len(markers) * 256
    num_syms = None
    num_syms_off = None
    for back in (8, 16, 4):
        val = struct.unpack_from("<I", data, names_off - back)[0]
        if lo_n <= val <= hi_n:
            num_syms = val
            num_syms_off = names_off - back
            break
    if num_syms is None or num_syms_off is None:
        raise ValueError(f"Could not locate kallsyms_num_syms in [{lo_n}, {hi_n}]")

    rel_base = None
    rel_base_off = None
    for back in (8, 16, 24):
        cand_rb = struct.unpack_from("<Q", data, num_syms_off - back)[0]
        if (cand_rb & 0xFFFFFF0000000000) == 0xFFFFFF0000000000 and (cand_rb & 0xFFF) == 0:
            rel_base = cand_rb
            rel_base_off = num_syms_off - back
            break
    if rel_base is None or rel_base_off is None:
        raise ValueError("Could not locate kallsyms_relative_base")

    offs_sz = num_syms * 4
    offs_off = (rel_base_off - offs_sz) & ~7
    if struct.unpack_from("<i", data, offs_off)[0] != 0:
        offs_off = rel_base_off - offs_sz
    offsets = struct.unpack_from(f"<{num_syms}i", data, offs_off)

    syms: Dict[str, Tuple[int, str]] = {}
    cur = names_off
    for i in range(num_syms):
        ln = data[cur]
        cur += 1
        if ln & 0x80:
            ln = (ln & 0x7F) | (data[cur] << 7)
            cur += 1
        raw_name = data[cur : cur + ln]
        cur += ln
        expanded = "".join(tokens[b] for b in raw_name)
        stype = expanded[0]
        sname = expanded[1:]
        off = offsets[i]
        addr = rel_base + off if off >= 0 else (rel_base - 1 - off)
        if sname not in syms:
            syms[sname] = (addr, stype)

    _text = syms["_text"][0]

    def va_to_off(va: int) -> int:
        return va - _text

    exported: Dict[str, Dict[str, object]] = {}
    for kind, ks_start, ks_stop, kc_start, kc_stop in [
        ("EXPORT", "__start___ksymtab", "__stop___ksymtab", "__start___kcrctab", "__stop___kcrctab"),
        ("GPL", "__start___ksymtab_gpl", "__stop___ksymtab_gpl", "__start___kcrctab_gpl", "__stop___kcrctab_gpl"),
    ]:
        s0 = va_to_off(syms[ks_start][0])
        s1 = va_to_off(syms[ks_stop][0])
        c0 = va_to_off(syms[kc_start][0])
        c1 = va_to_off(syms[kc_stop][0])
        n_ks = (s1 - s0) // 12
        n_kc = (c1 - c0) // 4
        if n_ks != n_kc:
            raise ValueError(f"{kind} table count mismatch: ksymtab={n_ks}, kcrctab={n_kc}")
        for i in range(n_ks):
            entry_off = s0 + i * 12
            val_rel, name_rel, ns_rel = struct.unpack_from("<iii", data, entry_off)
            name_off = entry_off + 4 + name_rel
            name_end = data.index(b"\x00", name_off)
            name = data[name_off:name_end].decode("ascii", errors="replace")
            ns = ""
            if ns_rel != 0:
                ns_off = entry_off + 8 + ns_rel
                ns_end = data.index(b"\x00", ns_off)
                ns = data[ns_off:ns_end].decode("ascii", errors="replace")
            crc = struct.unpack_from("<I", data, c0 + i * 4)[0]
            fn_off = entry_off + val_rel
            kcfi_word = struct.unpack_from("<I", data, fn_off - 4)[0] if 4 <= fn_off < len(data) else None
            exported[name] = {"crc": crc, "kind": kind, "ns": ns, "kcfi_word": kcfi_word}

    cert_der = b""
    if "system_certificate_list" in syms and "system_certificate_list_size" in syms:
        cert_va = syms["system_certificate_list"][0]
        cert_sz_va = syms["system_certificate_list_size"][0]
        cert_sz = struct.unpack_from("<Q", data, va_to_off(cert_sz_va))[0]
        cert_der = data[va_to_off(cert_va) : va_to_off(cert_va) + cert_sz]

    return syms, exported, cert_der


def scan_live_ko_dirs(ko_dirs: List[Path], exported: Dict[str, Dict[str, object]], vermagic: str):
    """Cross-check actual .ko files on disk against the candidate kernel Image."""
    mod_exports: Dict[str, int] = {}
    mods = []
    sig_marker = b"~Module signature appended~\n"
    for root in ko_dirs:
        for ko in sorted(root.rglob("*.ko")):
            raw = ko.read_bytes()
            data = raw
            if raw.endswith(sig_marker):
                mo = len(raw) - len(sig_marker) - 12
                sl = struct.unpack_from(">I", raw, mo + 8)[0]
                data = raw[: mo - sl]
            e_shoff = struct.unpack_from("<Q", data, 40)[0]
            e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 58)
            shdrs = [struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize) for i in range(e_shnum)]
            shstr = data[shdrs[e_shstrndx][4] : shdrs[e_shstrndx][4] + shdrs[e_shstrndx][5]]
            secs = {shstr[sh[0] : shstr.index(b"\0", sh[0])].decode("utf-8", errors="replace"): (i, sh) for i, sh in enumerate(shdrs)}

            versions: Dict[str, int] = {}
            if "__versions" in secs:
                _, sh = secs["__versions"]
                for pos in range(0, sh[5], 64):
                    crc = struct.unpack_from("<Q", data, sh[4] + pos)[0] & 0xFFFFFFFF
                    sym = data[sh[4] + pos + 8 : sh[4] + pos + 64].split(b"\0", 1)[0].decode(errors="replace")
                    if sym:
                        versions[sym] = crc

            ko_vm = ""
            if ".modinfo" in secs:
                _, sh = secs[".modinfo"]
                for item in data[sh[4] : sh[4] + sh[5]].split(b"\0"):
                    if item.startswith(b"vermagic="):
                        ko_vm = item[len(b"vermagic=") :].decode(errors="replace")

            syms = []
            kcfi = {}
            if ".symtab" in secs:
                _, sh = secs[".symtab"]
                strtab = data[shdrs[sh[6]][4] : shdrs[sh[6]][4] + shdrs[sh[6]][5]]
                for pos in range(0, sh[5], sh[9] or 24):
                    st_name, st_info, _, st_shndx, st_value, _ = struct.unpack_from("<IBBHQQ", data, sh[4] + pos)
                    sname = strtab[st_name : strtab.index(b"\0", st_name)].decode(errors="replace")
                    syms.append((sname, st_shndx, st_value))
                    if sname.startswith("__kcfi_typeid_"):
                        kcfi[sname[len("__kcfi_typeid_") :]] = st_value & 0xFFFFFFFF

            rela_by_target = {sh[7]: sh for sh in shdrs if sh[1] == 4}
            for ks_sec, kc_sec in [("__ksymtab", "__kcrctab"), ("__ksymtab_gpl", "__kcrctab_gpl")]:
                if ks_sec not in secs or kc_sec not in secs:
                    continue
                ks_idx, ks_sh = secs[ks_sec]
                _, kc_sh = secs[kc_sec]
                n = ks_sh[5] // 12
                crcs = struct.unpack_from(f"<{n}I", data, kc_sh[4])
                r_sh = rela_by_target.get(ks_idx)
                if not r_sh:
                    continue
                for pos in range(0, r_sh[5], 24):
                    r_offset, r_info, r_addend = struct.unpack_from("<QQq", data, r_sh[4] + pos)
                    if r_offset % 12 == 4:
                        idx = r_offset // 12
                        sname, shndx, sval = syms[r_info >> 32]
                        if sname.startswith("__kstrtab_"):
                            exp_name = sname[len("__kstrtab_") :]
                        elif shndx < len(shdrs):
                            t_off = shdrs[shndx][4] + sval + r_addend
                            exp_name = data[t_off : data.index(b"\0", t_off)].decode("ascii", errors="replace")
                        else:
                            exp_name = sname
                        mod_exports[exp_name] = crcs[idx]

            mods.append((ko.name, ko_vm, versions, kcfi))

    vm_suffix = vermagic.split(" ", 1)[1] if " " in vermagic else vermagic
    missing = []
    crc_bad = []
    kcfi_bad = []
    vm_bad = []
    for name, ko_vm, versions, kcfi in mods:
        ko_suffix = ko_vm.split(" ", 1)[1] if " " in ko_vm else ko_vm
        if ko_suffix != vm_suffix:
            vm_bad.append((name, ko_vm))
        for sym, crc in versions.items():
            if sym in exported:
                if exported[sym]["crc"] != crc:
                    crc_bad.append((name, sym, hex(crc), hex(exported[sym]["crc"])))
            elif sym in mod_exports:
                if mod_exports[sym] != crc:
                    crc_bad.append((name, sym, hex(crc), hex(mod_exports[sym])))
            else:
                missing.append((name, sym, hex(crc)))
        for sym, tid in kcfi.items():
            if sym in exported and exported[sym]["kcfi_word"] is not None:
                if exported[sym]["kcfi_word"] != tid:
                    kcfi_bad.append((name, sym, hex(tid), hex(exported[sym]["kcfi_word"])))
    return len(mods), vm_bad, missing, crc_bad, kcfi_bad


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(description="Verify TB710FU ARM64 kernel Image against Stock 059 / R2 vendor-module ABI.")
    ap.add_argument("--image", required=True, type=Path, help="Path to uncompressed ARM64 Image or Android boot.img v4")
    ap.add_argument("--baseline", type=Path, default=DEFAULT_BASELINE, help="Path to r2-abi-baseline.json")
    ap.add_argument("--require-4g", action="store_true", help="Require 4 GiB pool symbols/markers (gunyah-terminal-4g.patch)")
    ap.add_argument("--require-teardown-drain", action="store_true", help="Require teardown-drain symbols (draft-gunyah-teardown-drain.patch)")
    ap.add_argument("--allow-untrimmed-ksyms", action="store_true", help="Allow CONFIG_TRIM_UNUSED_KSYMS=n (superset of 8,068 exports)")
    ap.add_argument("--ko-dir", type=Path, action="append", default=[], help="Optional directory of extracted .ko modules to verify live")
    args = ap.parse_args(argv)

    base = json.loads(args.baseline.read_text(encoding="utf-8"))
    data, kind = load_image_bytes(args.image)
    sha256 = hashlib.sha256(data).hexdigest()

    failures: List[str] = []
    warnings: List[str] = []

    def check(cond: bool, ok_msg: str, fail_msg: str):
        if cond:
            print(f"[PASS] {ok_msg}")
        else:
            print(f"[FAIL] {fail_msg}")
            failures.append(fail_msg)

    print(f"Target: {args.image} ({kind}, {len(data):,} bytes, sha256={sha256})")

    # 1. ARM64 Image header
    magic_ok = len(data) >= 4096 and data[56:60] == b"ARM\x64"
    img_size = struct.unpack_from("<Q", data, 16)[0] if len(data) >= 64 else 0
    flags = struct.unpack_from("<Q", data, 24)[0] if len(data) >= 64 else 0
    check(
        magic_ok and img_size >= len(data) and (flags & 7) == 2,
        f"ARM64 Image header valid (image_size={img_size:,}, flags=0x{flags:x}, LE 4 KiB pages)",
        f"Invalid ARM64 Image header (magic={data[56:60]!r}, image_size={img_size}, flags=0x{flags:x})",
    )

    # 2. Banner & vermagic
    banners = [m.group(0).decode("utf-8", errors="replace").strip() for m in re.finditer(rb"Linux version [^\x00\n]+", data)]
    banner = banners[0] if banners else ""
    expected_rel = base["uts_release"]
    expected_vm = base["vermagic"]
    expected_cc = base["compiler"]["cc_version_text"]
    expected_lld = base["compiler"]["lld_banner"]

    check(
        banner.startswith(f"Linux version {expected_rel} "),
        f"UTS_RELEASE exact match: {expected_rel}",
        f"UTS_RELEASE mismatch (expected {expected_rel!r}, banner={banner[:120]!r})",
    )
    check(
        expected_vm.encode() in data,
        f"vermagic exact match: {expected_vm}",
        f"vermagic string missing: expected {expected_vm!r}",
    )
    check(
        expected_cc in banner and expected_lld in banner,
        f"Toolchain banner exact match: AOSP Clang {base['compiler']['clang_revision']} ({expected_lld})",
        f"Toolchain mismatch (expected {expected_cc!r} + {expected_lld!r}; got {banner!r})",
    )

    # 3. IKCFG_ST .config invariants
    cfg = extract_ikcfg(data)
    cfg_mismatches = []
    for k, want in base["required_config"].items():
        if args.allow_untrimmed_ksyms and k in ("CONFIG_TRIM_UNUSED_KSYMS", "CONFIG_UNUSED_KSYMS_WHITELIST"):
            continue
        got = cfg.get(k, "<ABSENT>")
        if got != want:
            cfg_mismatches.append(f"{k}: got {got}, want {want}")
    check(
        not cfg_mismatches,
        f"IKCFG_ST config invariants: {len(base['required_config'])}/{len(base['required_config'])} matched",
        "IKCFG_ST mismatches:\n  - " + "\n  - ".join(cfg_mismatches),
    )

    # Toolchain numeric config checks + pahole warning
    cc_ver = cfg.get("CONFIG_CLANG_VERSION", "<ABSENT>")
    lld_ver = cfg.get("CONFIG_LLD_VERSION", "<ABSENT>")
    pahole_ver = int(cfg.get("CONFIG_PAHOLE_VERSION", "0")) if cfg.get("CONFIG_PAHOLE_VERSION", "").isdigit() else 0
    check(
        cc_ver == base["compiler"]["clang_version_num"] and lld_ver == base["compiler"]["lld_version_num"],
        f"CONFIG_CLANG_VERSION={cc_ver}, CONFIG_LLD_VERSION={lld_ver}",
        f"Compiler version mismatch: CONFIG_CLANG_VERSION={cc_ver} (want {base['compiler']['clang_version_num']}), CONFIG_LLD_VERSION={lld_ver}",
    )
    if pahole_ver == 124:
        warnings.append("CONFIG_PAHOLE_VERSION=124 (Debian Bookworm pahole triggers DW_TAG_label BTF warnings; prefer pahole 1.25+ or AOSP 1.23)")
        print(f"[WARN] {warnings[-1]}")
    else:
        print(f"[PASS] CONFIG_PAHOLE_VERSION={pahole_ver}")

    # 4. kallsyms, built-in cert, __ksymtab/__kcrctab, KCFI
    syms, exported, cert_der = parse_kallsyms_and_ksymtab(data)
    cert_sha = hashlib.sha256(cert_der).hexdigest()
    want_cert = base["module_cert"]
    check(
        len(cert_der) == want_cert["der_bytes"] and cert_sha == want_cert["der_sha256"],
        f"Built-in X.509 cert exact match ({len(cert_der)} bytes, sha256={cert_sha[:16]}..., serial={want_cert['serial']})",
        f"Built-in X.509 cert mismatch (got {len(cert_der)} bytes sha256={cert_sha}, want {want_cert['der_bytes']} bytes sha256={want_cert['der_sha256']})",
    )

    # 5. All 3,267 required vmlinux symbols + CRCs
    req_crcs: Dict[str, str] = base["required_vmlinux_crcs"]
    missing_syms = []
    bad_crcs = []
    for sym, hex_crc in req_crcs.items():
        want_crc = int(hex_crc, 16)
        if sym not in exported:
            missing_syms.append(sym)
        elif exported[sym]["crc"] != want_crc:
            bad_crcs.append((sym, f"0x{exported[sym]['crc']:08x}", hex_crc))
    check(
        not missing_syms and not bad_crcs,
        f"MODVERSIONS KMI CRCs: {len(req_crcs)}/{len(req_crcs)} stock-required vmlinux symbols matched (total exported={len(exported)})",
        f"MODVERSIONS KMI failure: missing={len(missing_syms)} {missing_syms[:10]}, crc_mismatch={len(bad_crcs)} {bad_crcs[:10]}",
    )

    if not args.allow_untrimmed_ksyms:
        want_total = base["module_inventory"]["vmlinux_exported_symbols"]
        check(
            len(exported) == want_total,
            f"Exact trimmed KMI export count: {len(exported)}/{want_total}",
            f"Export count drift: got {len(exported)}, want {want_total} (pass --allow-untrimmed-ksyms if intentionally untrimmed)",
        )

    # 6. All 186 vmlinux-exported KCFI prologue type IDs
    req_kcfi: Dict[str, str] = base["required_vmlinux_kcfi_typeids"]
    kcfi_bad = []
    for sym, hex_tid in req_kcfi.items():
        want_tid = int(hex_tid, 16)
        got_word = exported.get(sym, {}).get("kcfi_word")
        if got_word != want_tid:
            kcfi_bad.append((sym, hex(got_word) if got_word is not None else "None", hex_tid))
    check(
        not kcfi_bad,
        f"KCFI prologue type IDs: {len(req_kcfi)}/{len(req_kcfi)} vmlinux indirect-call targets matched",
        f"KCFI prologue mismatch ({len(kcfi_bad)}/{len(req_kcfi)}): {kcfi_bad[:10]}",
    )

    # 7. Feature markers
    if args.require_4g:
        has_4g_sym = "gb_gunyah_pool_info" in syms
        has_4g_log = b"gb-ram-pool-v1: %u MiB exceeds half of RAM; using %u MiB" in data
        check(
            has_4g_sym and has_4g_log,
            "4 GiB reserve pool markers present (gb_gunyah_pool_info + 8 GB fallback message)",
            f"4 GiB markers missing (gb_gunyah_pool_info={has_4g_sym}, fallback_log={has_4g_log})",
        )
    if args.require_teardown_drain:
        has_drain_sym = "gb_gunyah_pool_wait" in syms
        check(
            has_drain_sym,
            "Teardown-drain marker present (gb_gunyah_pool_wait)",
            "Teardown-drain marker missing (gb_gunyah_pool_wait not in kallsyms)",
        )

    # 8. Optional live .ko scan
    if args.ko_dir:
        n_mods, vm_bad, ko_miss, ko_crc_bad, ko_kcfi_bad = scan_live_ko_dirs(args.ko_dir, exported, expected_vm)
        check(
            not vm_bad and not ko_miss and not ko_crc_bad and not ko_kcfi_bad,
            f"Live .ko audit: {n_mods} modules verified (0 vermagic, 0 missing, 0 CRC, 0 KCFI mismatches)",
            f"Live .ko audit failed across {n_mods} modules: vm_bad={len(vm_bad)}, missing={len(ko_miss)} {ko_miss[:5]}, crc_bad={len(ko_crc_bad)} {ko_crc_bad[:5]}, kcfi_bad={len(ko_kcfi_bad)} {ko_kcfi_bad[:5]}",
        )

    print("---")
    if failures:
        print(f"RESULT: FAIL ({len(failures)} failed check(s), {len(warnings)} warning(s))")
        return 1
    print(f"RESULT: PASS (all ABI gates passed, {len(warnings)} warning(s))")
    return 0


if __name__ == "__main__":
    sys.exit(main())
