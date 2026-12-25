//! Offline TB710FU fork releases. No device I/O, OTA payloads or write plans.
//! A separately trusted digest pins fork-update.json, which pins SHA256SUMS,
//! which covers the original ROM manifest, images ledger and all other assets.
use crate::rom_release::{self, PARTITIONS};
use anyhow::{Context, Result, ensure};
use gb_core::digest;
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, fs, io::Write, path::Path};

mod package;
#[cfg(test)]
mod tests;

pub const MANIFEST: &str = "fork-update.json";
pub const DEVICE: &str = "TB710FU";
pub const STOCK_BASE: &str =
    "Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/ZUI_17.5.04.059_260327_ROW:user/release-keys";
// The one pre-channel release. Never infer a version from a directory, date,
// donor build, filename or an arbitrary package that lacks the sidecar.
const R2_ID: &str = "googlebookos-tb710fu-alpha1-r2-device-20261021";
const R2_SUMS: &str = "f2e5e58fe36f4c18167ce6fabc33a729d93251bfae6b35444f4477f7998d7c04";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ForkUpdateManifest {
    pub schema_version: u32,
    /// Monotonic fork sequence, unrelated to hardware rollback indices.
    pub version: u64,
    pub release_id: String,
    pub device: String,
    pub required_stock_base: String,
    pub minimum_compatible_port_version: u64,
    pub sha256sums_sha256: String,
    /// Raw, unpersonalized image digests, keyed by unsuffixed partition.
    #[serde(deserialize_with = "rom_release::unique_images")]
    pub images: BTreeMap<String, String>,
    pub preserves_userdata: bool,
    pub blocks_donor_ota: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub release_notes_url: Option<String>,
    /// An explicit exception issued by the *installed* release for one
    /// previously qualified target. Never an override of AVB or either floor.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rollback_to_manifest_sha256: Option<String>,
}

fn valid_pin(value: &str) -> bool {
    value.len() == 64
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

impl ForkUpdateManifest {
    pub fn validate(&self) -> Result<()> {
        ensure!(self.schema_version == 1, "unsupported fork manifest schema");
        ensure!(
            self.device == DEVICE,
            "wrong device; only TB710FU is supported"
        );
        ensure!(
            self.required_stock_base == STOCK_BASE,
            "wrong stock base; expected {STOCK_BASE}"
        );
        ensure!(
            self.preserves_userdata && self.blocks_donor_ota,
            "release must preserve userdata and block donor OTAs"
        );
        ensure!(
            (1..=self.version).contains(&self.minimum_compatible_port_version),
            "invalid minimum compatible port version"
        );
        ensure!(
            self.release_id.len() <= 96
                && self
                    .release_id
                    .as_bytes()
                    .first()
                    .is_some_and(u8::is_ascii_alphanumeric)
                && self
                    .release_id
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b)),
            "invalid release ID"
        );
        ensure!(
            valid_pin(&self.sha256sums_sha256)
                && self
                    .rollback_to_manifest_sha256
                    .as_deref()
                    .is_none_or(valid_pin),
            "invalid fork checksum pin"
        );
        ensure!(
            self.images.len() == PARTITIONS.len()
                && PARTITIONS
                    .iter()
                    .all(|p| self.images.get(*p).is_some_and(|sha| valid_pin(sha))),
            "expected SHA-256 for exactly nine ROM partitions"
        );
        if let Some(url) = &self.release_notes_url {
            ensure!(
                url == &format!(
                    "https://github.com/Meapri/googlebookos-tb710fu/releases/tag/{}",
                    self.release_id
                ),
                "release notes must identify this fork release"
            );
        }
        Ok(())
    }
}

/// Constructed only after checking the package contents. With no independent
/// pin, check/plan are useful for integrity inspection, never authorization.
#[derive(Debug)]
pub struct VerifiedRelease {
    manifest: ForkUpdateManifest,
    sha256: String,
    pinned: bool,
    layout: package::Layout,
}

impl VerifiedRelease {
    pub fn manifest(&self) -> &ForkUpdateManifest {
        &self.manifest
    }

    /// SHA-256 of the exact sidecar bytes (of SHA256SUMS for the R2 baseline).
    pub fn sha256(&self) -> &str {
        &self.sha256
    }

    pub fn is_pinned(&self) -> bool {
        self.pinned
    }

    /// Leaf images whose descriptors must be authenticated by signed parents.
    pub fn unsigned_leaves(&self) -> &[String] {
        &self.layout.unsigned_leaves
    }

    /// This is a template comparison. The installer always handles all nine.
    pub fn changed_partitions(&self, target: &Self) -> Vec<&'static str> {
        PARTITIONS
            .iter()
            .copied()
            .filter(|p| self.manifest.images[*p] != target.manifest.images[*p])
            .collect()
    }
}

/// Verify both checksum ledgers, the ROM report, compressed bytes and actual
/// decoded templates. Missing sidecars are acceptable only for the pinned R2.
pub fn verify_update_package(dir: &Path, expected_sha256: Option<&str>) -> Result<VerifiedRelease> {
    let sidecar = dir.join(MANIFEST);
    let present = match fs::symlink_metadata(&sidecar) {
        Ok(_) => true,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
        Err(e) => return Err(e.into()),
    };
    let (manifest, sha256, layout) = if present {
        let raw = package::read_metadata(&sidecar)?;
        let sha = digest(&raw);
        ensure!(
            expected_sha256.is_none_or(|pin| pin == sha),
            "fork-update.json SHA-256 pin mismatch"
        );
        let manifest: ForkUpdateManifest =
            serde_json::from_slice(&raw).context("invalid fork-update.json")?;
        manifest.validate()?;
        ensure!(
            manifest.version > 1
                && manifest.release_id != R2_ID
                && manifest.sha256sums_sha256 != R2_SUMS,
            "port version 1 and the R2 package are reserved for the pinned baseline"
        );
        let (verified, layout) = package::verify(dir, Some(&manifest.sha256sums_sha256), true)?;
        ensure!(
            manifest.release_id == verified.release_id && manifest.images == verified.images,
            "fork manifest disagrees with the ROM release ID or raw image digests"
        );
        ensure!(
            package::read_metadata(&sidecar)? == raw,
            "fork manifest changed during verification"
        );
        (manifest, sha, layout)
    } else {
        ensure!(
            expected_sha256.is_none_or(|pin| pin == R2_SUMS),
            "missing fork-update.json; only the pinned R2 baseline is supported"
        );
        let (baseline, layout) = package::verify(dir, Some(R2_SUMS), false)
            .context("missing fork-update.json; expected the exact R2 baseline")?;
        ensure!(baseline.release_id == R2_ID, "wrong R2 identity");
        (baseline, R2_SUMS.to_owned(), layout)
    };
    Ok(VerifiedRelease {
        manifest,
        sha256,
        pinned: expected_sha256.is_some() || !present,
        layout,
    })
}

/// Publisher operation. Keep the original package byte-for-byte intact, then
/// atomically add a deterministic sidecar without replacing an existing file.
pub fn create_update_manifest(
    dir: &Path,
    version: u64,
    minimum: u64,
    release_notes_url: Option<String>,
    rollback_to_manifest_sha256: Option<String>,
) -> Result<VerifiedRelease> {
    ensure!(
        version > 1 && (1..=version).contains(&minimum),
        "expected version >= 2 and 1 <= minimum <= version"
    );
    let (mut manifest, layout) = package::verify(dir, None, false)?;
    ensure!(
        manifest.release_id != R2_ID && manifest.sha256sums_sha256 != R2_SUMS,
        "cannot relabel the R2 baseline"
    );
    manifest.version = version;
    manifest.minimum_compatible_port_version = minimum;
    manifest.release_notes_url = release_notes_url;
    manifest.rollback_to_manifest_sha256 = rollback_to_manifest_sha256;
    manifest.validate()?;
    let mut raw = serde_json::to_vec_pretty(&manifest)?;
    raw.push(b'\n');
    let mut file = tempfile::NamedTempFile::new_in(dir)?;
    file.write_all(&raw)?;
    file.as_file().sync_all()?;
    file.persist_noclobber(dir.join(MANIFEST))
        .map_err(|e| e.error)?;
    Ok(VerifiedRelease {
        manifest,
        sha256: digest(&raw),
        pinned: false,
        layout,
    })
}

/// No version comparison grants permission to change AVB indices or a slot.
pub fn check_upgrade_compatibility(
    current: &VerifiedRelease,
    target: &VerifiedRelease,
    allow_downgrade: bool,
) -> Result<()> {
    let from = &current.manifest;
    let to = &target.manifest;
    from.validate()?;
    to.validate()?;
    ensure!(
        from.version >= to.minimum_compatible_port_version,
        "installed port {} is below the required minimum {}",
        from.version,
        to.minimum_compatible_port_version
    );
    ensure!(
        current.layout.image_bytes == target.layout.image_bytes,
        "partition sizes differ; the installer cannot resize the fixed layout"
    );
    if to.version == from.version {
        ensure!(
            current.sha256 == target.sha256,
            "same port version has different release contents"
        );
    } else {
        ensure!(
            from.release_id != to.release_id,
            "a release ID cannot be reused for another version"
        );
    }
    if to.version < from.version {
        ensure!(
            allow_downgrade
                && current.pinned
                && target.pinned
                && to.version >= from.minimum_compatible_port_version
                && from.rollback_to_manifest_sha256.as_deref() == Some(target.sha256()),
            "downgrade refused: require trusted pins, an exact installed-release rollback authorization, a compatible version and --allow-downgrade"
        );
    }
    Ok(())
}
