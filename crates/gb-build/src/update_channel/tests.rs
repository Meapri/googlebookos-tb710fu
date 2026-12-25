use super::*;
use crate::rom_release::{Asset, Report};
use flate2::{Compression, write::GzEncoder};
use serde_json::json;
use tempfile::{TempDir, tempdir};

// Small, unsigned structure fixtures. They exercise the static channel checks,
// not boot acceptance. Build the directory directly on both Linux and macOS.
fn image(name: &str) -> Vec<u8> {
    let mut raw = vec![0; 8192];
    let offset = if matches!(name, "vbmeta" | "vbmeta_system") {
        0
    } else {
        let footer = &mut raw[8192 - 64..];
        footer[..4].copy_from_slice(b"AVBf");
        footer[20..28].copy_from_slice(&4096_u64.to_be_bytes());

        4096
    };
    let h = &mut raw[offset..];
    h[..4].copy_from_slice(b"AVB0");
    h[31] = match name {
        "vbmeta" | "boot" => 2,
        "vbmeta_system" => 1,
        _ => 0,
    };
    let mut pos = 256;
    if name == "vbmeta" {
        for (name, loc) in [("boot", 3), ("recovery", 1), ("vbmeta_system", 2)] {
            let size = (92 + name.len()).next_multiple_of(8);
            h[pos + 7] = 4;
            h[pos + 15] = (size - 16) as u8;
            h[pos + 19] = loc;
            h[pos + 23] = name.len() as u8;
            h[pos + 92..pos + 92 + name.len()].copy_from_slice(name.as_bytes());
            pos += size;
        }
    }
    let leaves: &[&str] = match name {
        "vbmeta" => &["init_boot", "vendor_boot", "vendor"],
        "vbmeta_system" => &["system", "system_ext", "product"],
        _ => &[name],
    };
    for leaf in leaves {
        let size = (132 + leaf.len()).next_multiple_of(8);
        h[pos + 7] = 2;
        h[pos + 15] = (size - 16) as u8;
        h[pos + 59] = leaf.len() as u8;
        h[pos + 132..pos + 132 + leaf.len()].copy_from_slice(leaf.as_bytes());
        pos += size;
    }
    let size = (pos as u64 - 256).to_be_bytes();
    h[20..28].copy_from_slice(&size);
    h[104..112].copy_from_slice(&size);
    if offset != 0 {
        raw[8192 - 36..8192 - 28].copy_from_slice(&(pos as u64).to_be_bytes());
    }
    raw
}

fn archive(dir: &Path, name: &str, data: &[u8], compression: Compression) -> Asset {
    let mut gz = GzEncoder::new(Vec::new(), compression);
    gz.write_all(data).unwrap();
    let bytes = gz.finish().unwrap();
    let filename = format!("{name}.img.gz");
    fs::write(dir.join(&filename), &bytes).unwrap();
    Asset {
        filename,
        sha256: digest(&bytes),
        bytes: bytes.len() as u64,
        image_sha256: digest(data),
        image_bytes: data.len() as u64,
        roundtrip_verified: true,
    }
}

fn sums(dir: &Path) {
    let mut files = fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().path())
        .collect::<Vec<_>>();
    files.sort();
    let mut text = String::new();
    for path in files {
        let name = path.file_name().unwrap().to_str().unwrap();
        if name != "SHA256SUMS" && name != MANIFEST {
            text.push_str(&format!("{}  {name}\n", gb_core::hash_file(&path).unwrap()));
        }
    }
    fs::write(dir.join("SHA256SUMS"), text).unwrap();
}

fn write_report(dir: &Path, report: &Report) {
    fs::write(
        dir.join("manifest.json"),
        serde_json::to_vec(report).unwrap(),
    )
    .unwrap();
    let raw = report
        .images
        .iter()
        .map(|(name, asset)| format!("{}  {name}.img\n", asset.image_sha256))
        .collect::<String>();
    fs::write(dir.join("IMAGES_SHA256SUMS"), raw).unwrap();
    sums(dir);
}

fn fixture(id: &str, changed: &[&str]) -> TempDir {
    let dir = tempdir().unwrap();
    let report = Report {
        schema_version: 1,
        id: id.into(),
        device: DEVICE.into(),
        source_commit: "a".repeat(40),
        status: "images_packaged_and_roundtrip_verified".into(),
        images: PARTITIONS
            .iter()
            .map(|&name| {
                let mut raw = image(name);
                if changed.contains(&name) {
                    raw[1024] = 1;
                }
                (
                    name.to_owned(),
                    archive(dir.path(), name, &raw, Compression::fast()),
                )
            })
            .collect(),
        metadata: json!({
            "target_stock_fingerprint": STOCK_BASE,
            "supported_slots": ["a"],
            "installation": {"transport": "edl_only", "requires_device_personalization":true, "automatic_reset":false},
            "avb":{"template_index":0, "flags":0},
        }),
        firmware_flashed: false,
        clean_install_tested_by_packager: false,
    };
    fs::write(dir.path().join("INSTALL.md"), b"fixture").unwrap();
    write_report(dir.path(), &report);
    dir
}

fn report(dir: &Path) -> Report {
    serde_json::from_slice(&fs::read(dir.join("manifest.json")).unwrap()).unwrap()
}

fn publish(dir: &Path, version: u64, minimum: u64, rollback: Option<&str>) -> VerifiedRelease {
    let created =
        create_update_manifest(dir, version, minimum, None, rollback.map(str::to_owned)).unwrap();
    verify_update_package(dir, Some(created.sha256())).unwrap()
}

#[test]
fn reproducible_sidecar_is_pinned_and_never_replaced() {
    let a = fixture("port-2", &[]);
    let b = fixture("port-2", &[]);
    let before = fs::read(a.path().join("SHA256SUMS")).unwrap();
    let v2 = publish(a.path(), 2, 1, None);
    let same = publish(b.path(), 2, 1, None);
    assert_eq!(v2.sha256(), same.sha256());
    assert!(v2.is_pinned());
    assert!(!verify_update_package(a.path(), None).unwrap().is_pinned());
    assert_eq!(before, fs::read(a.path().join("SHA256SUMS")).unwrap());
    assert!(verify_update_package(a.path(), Some(&"0".repeat(64))).is_err());
    assert!(create_update_manifest(a.path(), 3, 1, None, None).is_err());
    assert_eq!(
        v2.sha256(),
        gb_core::hash_file(&a.path().join(MANIFEST)).unwrap()
    );
    assert!(check_upgrade_compatibility(&v2, &same, false).is_ok());
    assert!(v2.changed_partitions(&same).is_empty());
}

#[test]
fn delta_uses_raw_digests_and_numeric_port_versions() {
    let a = fixture("port-9", &[]);
    let b = fixture("port-10", &["system_ext", "boot"]);
    let mut r = report(b.path());
    let repacked = archive(b.path(), "product", &image("product"), Compression::none());
    assert_ne!(r.images["product"].sha256, repacked.sha256);
    r.images.insert("product".into(), repacked);
    write_report(b.path(), &r);
    let old = publish(a.path(), 9, 1, None);
    let new = publish(b.path(), 10, 9, None);
    check_upgrade_compatibility(&old, &new, false).unwrap();
    assert_eq!(old.changed_partitions(&new), ["boot", "system_ext"]);
    assert!(check_upgrade_compatibility(&new, &old, true).is_err());
}

#[test]
fn both_release_pins_authorization_and_operator_consent_are_required_for_rollback() {
    let a = fixture("v2", &[]);
    let b = fixture("v3", &["system"]);
    let old = publish(a.path(), 2, 1, None);
    let new = publish(b.path(), 3, 2, Some(old.sha256()));
    assert!(check_upgrade_compatibility(&new, &old, false).is_err());
    check_upgrade_compatibility(&new, &old, true).unwrap();
    let unpinned = verify_update_package(a.path(), None).unwrap();
    assert!(check_upgrade_compatibility(&new, &unpinned, true).is_err());
    let unpinned = verify_update_package(b.path(), None).unwrap();
    assert!(check_upgrade_compatibility(&unpinned, &old, true).is_err());
    let unrelated = publish(fixture("v2-alternate", &["product"]).path(), 2, 1, None);
    assert!(check_upgrade_compatibility(&new, &unrelated, true).is_err());
    let incompatible = publish(fixture("v4", &["system"]).path(), 4, 3, Some(old.sha256()));
    assert!(check_upgrade_compatibility(&incompatible, &old, true).is_err());
    assert!(check_upgrade_compatibility(&old, &incompatible, true).is_err());
    assert!(check_upgrade_compatibility(&old, &unrelated, false).is_err());
    let reused_id = publish(fixture("v2", &["product"]).path(), 3, 1, None);
    assert!(check_upgrade_compatibility(&old, &reused_id, false).is_err());
}

#[test]
fn unsupported_identity_flags_schema_and_partitions_are_refused() {
    let dir = fixture("v2", &[]);
    let verified = publish(dir.path(), 2, 1, None);
    let valid = serde_json::to_value(verified.manifest()).unwrap();
    for (key, value) in [
        ("schema_version", json!(2)),
        ("version", json!(1)),
        ("version", json!("2")),
        ("minimum_compatible_port_version", json!(0)),
        ("minimum_compatible_port_version", json!(3)),
        ("device", json!("donor")),
        ("required_stock_base", json!("ZUI_CN")),
        ("preserves_userdata", json!(false)),
        ("blocks_donor_ota", json!(false)),
        ("unknown", json!(true)),
        ("release_id", json!("other")),
        ("release_notes_url", json!("file:///tmp/notes")),
        ("sha256sums_sha256", json!("a".repeat(64))),
        ("rollback_to_manifest_sha256", json!("bad")),
    ] {
        let mut changed = valid.clone();
        changed[key] = value;
        fs::write(
            dir.path().join(MANIFEST),
            serde_json::to_vec(&changed).unwrap(),
        )
        .unwrap();
        assert!(
            verify_update_package(dir.path(), None).is_err(),
            "accepted {key}"
        );
    }
    for name in [
        "userdata", "persist", "modem", "metadata", "system_b", "../boot", "boot",
    ] {
        let mut changed = valid.clone();
        changed["images"][name] = json!("a".repeat(64));
        fs::write(
            dir.path().join(MANIFEST),
            serde_json::to_vec(&changed).unwrap(),
        )
        .unwrap();
        assert!(
            verify_update_package(dir.path(), None).is_err(),
            "accepted {name}"
        );
    }
    let repeated = serde_json::to_string(&valid)
        .unwrap()
        .replace("\"images\":{", "\"images\":{\"boot\":\"bad\",");
    assert!(serde_json::from_str::<ForkUpdateManifest>(&repeated).is_err());
}

#[test]
fn unrecognized_legacy_package_and_relabelled_r2_are_refused() {
    let dir = fixture(R2_ID, &[]);
    assert!(verify_update_package(dir.path(), None).is_err());
    assert!(create_update_manifest(dir.path(), 2, 1, None, None).is_err());
    assert!(!dir.path().join(MANIFEST).exists());
}

#[test]
fn wrong_report_and_unsafe_installation_policies_fail_before_publication() {
    let dir = fixture("v3", &[]);
    let original = report(dir.path());
    let mut r = report(dir.path());
    for pointer in [
        "/target_stock_fingerprint",
        "/installation/transport",
        "/installation/requires_device_personalization",
        "/installation/automatic_reset",
        "/supported_slots",
        "/avb/template_index",
        "/avb/flags",
    ] {
        r.metadata = original.metadata.clone();
        *r.metadata.pointer_mut(pointer).unwrap() = json!(1);
        write_report(dir.path(), &r);
        assert!(
            create_update_manifest(dir.path(), 3, 1, None, None).is_err(),
            "accepted {pointer}"
        );
    }
    r.metadata = original.metadata;
    r.device = "other".into();
    write_report(dir.path(), &r);
    assert!(create_update_manifest(dir.path(), 3, 1, None, None).is_err());
    r.device = DEVICE.into();
    r.images.get_mut("boot").unwrap().filename = "../boot.img.gz".to_owned();
    write_report(dir.path(), &r);
    assert!(create_update_manifest(dir.path(), 3, 1, None, None).is_err());
    assert!(!dir.path().join(MANIFEST).exists());
}

#[test]
fn strict_ledgers_require_complete_nonduplicated_flat_inventory() {
    let dir = fixture("v2", &[]);
    let path = dir.path();
    for file in ["SHA256SUMS", "IMAGES_SHA256SUMS"] {
        let original = fs::read_to_string(path.join(file)).unwrap();
        let first = original.lines().next().unwrap();
        for text in [
            format!("{original}{first}\n"),
            original[first.len() + 1..].to_owned(),
            format!("{original}{}  ../foreign\n", "a".repeat(64)),
            format!("{original}{}  userdata.img\n", "b".repeat(64)),
            format!("{}{}", "X", &original[1..]),
        ] {
            fs::write(path.join(file), text).unwrap();
            if file != "SHA256SUMS" {
                sums(path);
            }
            assert!(create_update_manifest(path, 2, 1, None, None).is_err());
        }
        fs::write(path.join(file), original).unwrap();
        sums(path);
    }
    fs::write(path.join("userdata.img.gz"), b"unsafe").unwrap();
    assert!(create_update_manifest(path, 2, 1, None, None).is_err());
    sums(path);
    assert!(create_update_manifest(path, 2, 1, None, None).is_err());
}

#[test]
fn missing_and_corrupted_archives_and_documents_are_rejected() {
    let dir = fixture("v3", &[]);
    let root = dir.path();
    let good = publish(root, 3, 1, None);
    for file in [
        "boot.img.gz",
        "INSTALL.md",
        "manifest.json",
        "IMAGES_SHA256SUMS",
        "SHA256SUMS",
        MANIFEST,
    ] {
        let p = root.join(file);
        let mut original = fs::read(&p).unwrap();
        fs::remove_file(&p).unwrap();
        assert!(
            verify_update_package(root, Some(good.sha256())).is_err(),
            "missing {file}"
        );
        original[0] ^= 1;
        fs::write(&p, &original).unwrap();
        assert!(
            verify_update_package(root, Some(good.sha256())).is_err(),
            "corrupt {file}"
        );
        original[0] ^= 1;
        fs::write(&p, &original).unwrap();
    }
}

#[test]
fn independently_recomputed_ledgers_cannot_fake_raw_images_or_avb_safety() {
    let dir = fixture("v3", &[]);
    let root = dir.path();
    for (name, offset) in [
        ("boot", 4096 + 119),
        ("init_boot", 4096 + 123),
        ("vbmeta_system", 127),
        ("vbmeta", 256 + 19),
        ("vendor", 8192 - 64),
        ("system", 8192 - 64 + 27),
        ("boot", 4096 + 31),
        ("init_boot", 4096 + 256 + 23),
    ] {
        let mut raw = image(name);
        raw[offset] ^= 1;
        let mut r = report(root);
        r.images
            .insert(name.into(), archive(root, name, &raw, Compression::fast()));
        write_report(root, &r);
        assert!(
            create_update_manifest(root, 3, 1, None, None).is_err(),
            "accepted {name} mutation at {offset}"
        );
        r.images.insert(
            name.into(),
            archive(root, name, &image(name), Compression::fast()),
        );
        write_report(root, &r);
    }
    let mut r = report(root);
    r.images.get_mut("boot").unwrap().image_sha256 = "f".repeat(64);
    write_report(root, &r);
    assert!(create_update_manifest(root, 3, 1, None, None).is_err());
    let mut r = report(root);
    r.images.insert(
        "boot".into(),
        archive(root, "boot", &image("boot"), Compression::fast()),
    );
    let mut bytes = fs::read(root.join("boot.img.gz")).unwrap();
    bytes.extend_from_within(..);
    let boot = r.images.get_mut("boot").unwrap();
    boot.bytes = bytes.len() as u64;
    boot.sha256 = digest(&bytes);
    fs::write(root.join("boot.img.gz"), bytes).unwrap();
    write_report(root, &r);
    assert!(create_update_manifest(root, 3, 1, None, None).is_err());
}

#[cfg(unix)]
#[test]
fn rejects_symlinks_even_when_the_referenced_bytes_match() {
    let root = fixture("port-v2", &[]);
    let good = publish(root.path(), 2, 1, None);
    let outside = tempdir().unwrap();
    for file in [
        "boot.img.gz",
        "manifest.json",
        "SHA256SUMS",
        "IMAGES_SHA256SUMS",
        MANIFEST,
    ] {
        let path = root.path().join(file);
        let target = outside.path().join(file);
        fs::rename(&path, &target).unwrap();
        std::os::unix::fs::symlink(&target, &path).unwrap();
        assert!(verify_update_package(root.path(), Some(good.sha256())).is_err());
        fs::remove_file(&path).unwrap();
        fs::rename(&target, &path).unwrap();
    }
}

#[test]
fn padded_avb_headers_are_streamed_but_changed_partition_sizes_block_upgrade() {
    let current = publish(fixture("v2", &[]).path(), 2, 1, None);
    let dir = fixture("v3", &[]);
    let mut r = report(dir.path());
    let mut raw = image("system");
    let footer = raw.split_off(raw.len() - 64);
    // The header referenced by the footer can be far outside the last buffer.
    raw.resize(3 * 1024 * 1024 - 64, 0);
    raw.extend_from_slice(&footer);
    r.images.insert(
        "system".into(),
        archive(dir.path(), "system", &raw, Compression::fast()),
    );
    write_report(dir.path(), &r);
    let next = publish(dir.path(), 3, 1, None);
    assert_eq!(next.unsigned_leaves().len(), 6);
    assert_eq!(current.changed_partitions(&next), ["system"]);
    assert!(check_upgrade_compatibility(&current, &next, false).is_err());
}

#[test]
fn metadata_and_decompression_limits_are_enforced() {
    let dir = fixture("v2", &[]);
    let root = dir.path();
    let mut r = report(root);
    let boot = r.images.get_mut("boot").unwrap();
    let original_len = boot.image_bytes;
    for length in [0, 1, 4096, original_len + 4096, u64::MAX] {
        r.images.get_mut("boot").unwrap().image_bytes = length;
        write_report(root, &r);
        assert!(create_update_manifest(root, 2, 1, None, None).is_err());
    }
    r.images.get_mut("boot").unwrap().image_bytes = original_len;
    write_report(root, &r);
    fs::File::create(root.join(MANIFEST))
        .unwrap()
        .set_len(256 * 1024 + 1)
        .unwrap();
    let error = verify_update_package(root, None).unwrap_err();
    assert!(error.to_string().contains("metadata too large"));
}

#[test]
fn rejects_duplicate_partitions_in_original_rom_report() {
    let dir = fixture("v2", &[]);
    let root = dir.path();
    let r = report(root);
    let value = serde_json::to_string(&r.images["boot"]).unwrap();
    let path = root.join("manifest.json");
    let data = fs::read_to_string(&path).unwrap().replacen(
        "\"images\":{",
        &format!("\"images\":{{\"boot\":{value},"),
        1,
    );
    fs::write(path, data).unwrap();
    sums(root);
    let error = create_update_manifest(root, 2, 1, None, None).unwrap_err();
    assert!(format!("{error:#}").contains("duplicate partition"));
}
