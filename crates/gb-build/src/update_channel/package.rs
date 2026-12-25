use super::{DEVICE, ForkUpdateManifest, MANIFEST, PARTITIONS, STOCK_BASE, valid_pin};
use crate::rom_release::{Asset, Report};
use anyhow::{Context, Result, ensure};
use flate2::bufread::GzDecoder;
use gb_core::{checkpoint, digest, hash_reader, open_regular_file};
use sha2::{Digest, Sha256};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File, OpenOptions},
    io::{BufRead, BufReader, Cursor, Read, Seek},
    path::Path,
};

const METADATA_LIMIT: u64 = 256 * 1024;
const EXTRAS: &[&str] = &[
    "INSTALL.md",
    "KNOWN_ISSUES.md",
    "LTBOX.md",
    "LICENSE",
    "NOTICE.md",
    "VALIDATION.json",
    "installer-source.zip",
    "kernel-source.tar.gz",
];

fn open(path: &Path) -> Result<File> {
    open_regular_file(path, OpenOptions::new().read(true))
}

pub(super) fn read_metadata(path: &Path) -> Result<Vec<u8>> {
    let file = open(path)?;
    ensure!(
        file.metadata()?.len() <= METADATA_LIMIT,
        "metadata too large: {}",
        path.display()
    );
    let mut raw = Vec::new();
    file.take(METADATA_LIMIT + 1).read_to_end(&mut raw)?;
    ensure!(
        raw.len() as u64 <= METADATA_LIMIT,
        "metadata grew while being read"
    );
    Ok(raw)
}

fn ledger(raw: &[u8]) -> Result<BTreeMap<&str, &str>> {
    let mut entries = BTreeMap::new();
    for line in std::str::from_utf8(raw)?.lines() {
        let (sha, name) = line.split_once("  ").context("invalid checksum line")?;
        ensure!(
            valid_pin(sha)
                && !name.is_empty()
                && name
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
                && !matches!(name, "." | ".."),
            "invalid checksum or unsafe filename"
        );
        ensure!(
            entries.insert(name, sha).is_none(),
            "duplicate checksum: {name}"
        );
    }
    ensure!(!entries.is_empty(), "empty checksum ledger");
    Ok(entries)
}

fn check_inventory(dir: &Path, sums: &BTreeMap<&str, &str>, sidecar: bool) -> Result<()> {
    let mut expected = BTreeSet::from(["manifest.json".to_owned(), "IMAGES_SHA256SUMS".to_owned()]);
    expected.extend(PARTITIONS.iter().map(|p| format!("{p}.img.gz")));
    expected.extend(
        EXTRAS
            .iter()
            .filter(|p| sums.contains_key(**p))
            .map(|p| p.to_string()),
    );
    ensure!(
        expected.iter().map(String::as_str).eq(sums.keys().copied()),
        "SHA256SUMS must cover exactly the ROM report, raw ledger, nine archives and optional release documents/sources"
    );
    expected.insert("SHA256SUMS".into());
    if sidecar {
        expected.insert(MANIFEST.into());
    }
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let name = entry.file_name();
        let name = name.to_str().context("invalid release filename")?;
        ensure!(
            entry.file_type()?.is_file() && expected.remove(name),
            "unexpected or non-regular release entry: {name}"
        );
    }
    ensure!(expected.is_empty(), "missing release assets: {expected:?}");
    Ok(())
}

#[derive(Debug, Default)]
pub(super) struct Layout {
    pub image_bytes: BTreeMap<String, u64>,
    pub unsigned_leaves: Vec<String>,
}

pub(super) fn verify(
    dir: &Path,
    expected: Option<&str>,
    sidecar: bool,
) -> Result<(ForkUpdateManifest, Layout)> {
    ensure!(
        fs::symlink_metadata(dir)?.is_dir(),
        "expected a real release directory"
    );
    let raw = read_metadata(&dir.join("SHA256SUMS"))?;
    let sums_sha = digest(&raw);
    ensure!(
        expected.is_none_or(|sha| sha == sums_sha),
        "SHA256SUMS digest mismatch"
    );
    let sums = ledger(&raw)?;
    check_inventory(dir, &sums, sidecar)?;
    let checked = |name: &str| -> Result<Vec<u8>> {
        let bytes = read_metadata(&dir.join(name))?;
        ensure!(digest(&bytes) == sums[name], "SHA-256 mismatch: {name}");
        Ok(bytes)
    };
    let report: Report =
        serde_json::from_slice(&checked("manifest.json")?).context("invalid ROM manifest")?;
    ensure!(
        report.schema_version == 1
            && report.device == DEVICE
            && report.status == "images_packaged_and_roundtrip_verified"
            && report.source_commit.len() == 40
            && report.source_commit.bytes().all(|b| b.is_ascii_hexdigit()),
        "unsupported ROM release, device or source commit"
    );
    let m = &report.metadata;
    ensure!(
        m["target_stock_fingerprint"] == STOCK_BASE,
        "wrong ROM stock base"
    );
    ensure!(
        m["supported_slots"] == serde_json::json!(["a"])
            && m["installation"]["transport"] == "edl_only"
            && m["installation"]["requires_device_personalization"] == true
            && m["installation"]["automatic_reset"] == false
            && m["avb"]["template_index"] == 0
            && m["avb"]["flags"] == 0,
        "only slot-A, zero-index, verification-enabled EDL templates with per-device personalization are supported"
    );
    let raw_ledger = checked("IMAGES_SHA256SUMS")?;
    let raw_sums = ledger(&raw_ledger)?;
    ensure!(
        raw_sums.len() == PARTITIONS.len() && report.images.len() == PARTITIONS.len(),
        "expected exactly nine raw image checksums and assets"
    );
    let mut images = BTreeMap::new();
    for &name in PARTITIONS {
        let asset = report
            .images
            .get(name)
            .with_context(|| format!("missing {name}"))?;
        ensure!(
            asset.filename == format!("{name}.img.gz")
                && asset.roundtrip_verified
                && (1..2_000_000_000).contains(&asset.bytes)
                && (1..=16 * 1024 * 1024 * 1024).contains(&asset.image_bytes)
                && asset.image_bytes.is_multiple_of(4096)
                && sums[asset.filename.as_str()] == asset.sha256
                && raw_sums.get(format!("{name}.img").as_str())
                    == Some(&asset.image_sha256.as_str()),
            "invalid asset or checksum disagreement: {name}"
        );
        images.insert(name.to_owned(), asset.image_sha256.clone());
    }
    for &name in EXTRAS {
        if let Some(sha) = sums.get(name) {
            ensure!(
                hash_reader(open(&dir.join(name))?)? == *sha,
                "SHA-256 mismatch: {name}"
            );
        }
    }
    let mut layout = Layout::default();
    let mut metadata = BTreeMap::new();
    for (name, asset) in &report.images {
        let info =
            verify_image(dir, name, asset).with_context(|| format!("verifying {name}.img.gz"))?;
        if info["algorithm_type"] == 0 {
            layout.unsigned_leaves.push(name.clone());
        }
        layout.image_bytes.insert(name.clone(), asset.image_bytes);
        metadata.insert(name.as_str(), info);
    }
    check_descriptors(&metadata)?;
    // A full image scan can take minutes. Recheck the installer's input
    // report against the original ledger before handing the directory back.
    checked("manifest.json")?;
    ensure!(
        read_metadata(&dir.join("SHA256SUMS"))? == raw,
        "release checksum ledger changed during verification"
    );
    Ok((
        ForkUpdateManifest {
            schema_version: 1,
            version: 1,
            release_id: report.id,
            device: DEVICE.to_owned(),
            required_stock_base: STOCK_BASE.to_owned(),
            minimum_compatible_port_version: 1,
            sha256sums_sha256: sums_sha,
            images,
            preserves_userdata: true,
            blocks_donor_ota: true,
            release_notes_url: None,
            rollback_to_manifest_sha256: None,
        },
        layout,
    ))
}

const MAX_AVB_BYTES: usize = 1024 * 1024;

fn verify_image(dir: &Path, name: &str, asset: &Asset) -> Result<serde_json::Value> {
    let mut archive = open(&dir.join(&asset.filename))?;
    ensure!(
        archive.metadata()?.len() == asset.bytes && hash_reader(&mut archive)? == asset.sha256,
        "compressed image size or SHA-256 mismatch"
    );
    archive.rewind()?;
    let mut gz = GzDecoder::new(BufReader::with_capacity(256 * 1024, archive));
    let mut hash = Sha256::new();
    let mut buffer = vec![0; 1024 * 1024];
    let mut offset = 0;
    let standalone = matches!(name, "vbmeta" | "vbmeta_system");
    let mut header_offset = None;
    let mut metadata = Vec::new();
    let mut footer = [0; 64];
    while offset < asset.image_bytes {
        checkpoint()?;
        let count = (asset.image_bytes - offset).min(buffer.len() as u64) as usize;
        let data = &mut buffer[..count];
        gz.read_exact(data).context("truncated raw image")?;
        hash.update(&*data);
        // A TB710FU footer can point several GiB back into a padded image.
        // Keep the last page-aligned AVB block. For a footer image, its
        // location and length must then agree exactly with the final footer.
        for (i, page) in data.as_chunks::<4096>().0.iter().enumerate() {
            let at = offset + (i * 4096) as u64;
            if page.starts_with(b"AVB0") {
                ensure!(
                    standalone || at != 0,
                    "unexpected standalone AVB header in {name}"
                );
                if !standalone || at == 0 {
                    header_offset = Some(at);
                    metadata.clear();
                }
            }
            if header_offset.is_some() && metadata.len() < MAX_AVB_BYTES {
                metadata.extend_from_slice(page);
            }
        }
        offset += count as u64;
        footer.copy_from_slice(&data[count - 64..]);
    }
    ensure!(
        gz.read(&mut [0])? == 0 && gz.into_inner().fill_buf()?.is_empty(),
        "raw image exceeds declared size or contains trailing gzip data"
    );
    ensure!(
        format!("{:x}", hash.finalize()) == asset.image_sha256,
        "raw image SHA-256 mismatch"
    );
    let at = header_offset.context("missing page-aligned AVB metadata")?;
    let number = |b: &[u8], i| -> Result<u64> { Ok(u64::from_be_bytes(b[i..i + 8].try_into()?)) };
    let aux = number(&metadata, 20)?;
    let length = 256_u64
        .checked_add(number(&metadata, 12)?)
        .and_then(|n| n.checked_add(aux))
        .context("AVB size overflow")?;
    ensure!(length <= metadata.len() as u64, "invalid AVB length");
    if standalone {
        ensure!(offset <= MAX_AVB_BYTES as u64, "oversized vbmeta");
    } else {
        ensure!(
            footer.starts_with(b"AVBf")
                && number(&footer, 12)? <= at
                && number(&footer, 20)? == at
                && number(&footer, 28)? == length
                && at + length <= offset - 64,
            "invalid AVB footer geometry"
        );
    }
    let info = gb_partition::avb(&mut Cursor::new(&metadata[..length as usize]), 0)?;
    ensure!(
        info["rollback_index"] == 0 && info["flags"] == 0 && info["rollback_index_location"] == 0,
        "non-neutral AVB rollback index, flags or header location"
    );
    let algorithm = info["algorithm_type"]
        .as_u64()
        .context("missing AVB algorithm")?;
    ensure!(
        match name {
            "boot" | "vbmeta" => algorithm == 2,
            "vbmeta_system" => algorithm == 1,
            _ => algorithm <= 2,
        },
        "unexpected AVB algorithm"
    );
    Ok(info)
}

// This checks the declared layout and descriptor equality only. Device reads,
// signature checks and rollback selection remain the installer's responsibility.
fn check_descriptors(metadata: &BTreeMap<&str, serde_json::Value>) -> Result<()> {
    let mut chains = BTreeMap::new();
    let mut descriptors = BTreeMap::new();
    for (&image, info) in metadata {
        for entry in info["descriptors"]
            .as_array()
            .context("missing descriptors")?
        {
            if entry["tag"] == 4 {
                let child = entry["partition"]
                    .as_str()
                    .context("missing AVB chain name")?;
                let location = entry["rollback_index_location"]
                    .as_u64()
                    .context("missing AVB chain location")?;
                ensure!(
                    image == "vbmeta" && chains.insert(child, location).is_none(),
                    "unexpected or duplicate AVB chain"
                );
            } else if entry["tag"] == 1 || entry["tag"] == 2 {
                let child = entry["partition"]
                    .as_str()
                    .context("missing AVB partition")?;
                let sha = entry["sha256"]
                    .as_str()
                    .context("missing descriptor digest")?;
                ensure!(
                    descriptors.insert((image, child), sha).is_none(),
                    "duplicate hash descriptor"
                );
            }
        }
    }
    ensure!(
        chains == BTreeMap::from([("boot", 3), ("recovery", 1), ("vbmeta_system", 2)]),
        "AVB rollback locations differ from the qualified R2 layout"
    );
    for (parent, name) in [
        ("vbmeta", "init_boot"),
        ("vbmeta", "vendor_boot"),
        ("vbmeta", "vendor"),
        ("vbmeta_system", "system"),
        ("vbmeta_system", "product"),
        ("vbmeta_system", "system_ext"),
    ] {
        let leaf = descriptors
            .get(&(name, name))
            .with_context(|| format!("missing {name} leaf descriptor"))?;
        ensure!(
            descriptors.get(&(parent, name)) == Some(leaf),
            "{name} descriptor differs from {parent}"
        );
    }
    Ok(())
}
