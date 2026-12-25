//! Command-line adapter for scripts/update-fork.sh. No device access.
use anyhow::{Context, Result, bail, ensure};
use gb_build::update_channel::{
    VerifiedRelease, check_upgrade_compatibility, create_update_manifest, verify_update_package,
};
use std::{env, path::Path};

fn show(release: &VerifiedRelease) {
    let m = release.manifest();
    println!(
        "{} v{} (minimum v{}) | {} | {}",
        m.release_id, m.version, m.minimum_compatible_port_version, m.device, m.required_stock_base
    );
    let source = if m.version == 1 {
        "pinned R2 SHA256SUMS"
    } else if release.is_pinned() {
        "pinned fork-update.json"
    } else {
        "fork-update.json, integrity only; publisher not authenticated"
    };
    println!("SHA-256 ({source}): {}", release.sha256());
    println!(
        "9/9 compressed and raw SHA-256 checks passed; neutral slot-A templates. Protected AVB floors unknown."
    );
    if !release.unsigned_leaves().is_empty() {
        println!(
            "AVB algorithm 0 in {}. Descriptors match their parents. An installer requiring individual signatures on these leaves will refuse preparation.",
            release.unsigned_leaves().join(", ")
        );
    }
}

fn main() -> Result<()> {
    let args = env::args_os()
        .skip(1)
        .map(|a| {
            a.into_string()
                .map_err(|_| anyhow::anyhow!("UTF-8 arguments required"))
        })
        .collect::<Result<Vec<_>>>()?;
    let mut args = args.iter().map(String::as_str);
    let mode = args
        .next()
        .context("expected check, manifest, plan or prepare")?;
    let first = Path::new(args.next().context("expected a release directory")?);
    if mode == "manifest" {
        let version = args.next().context("missing port version")?.parse()?;
        let minimum = args
            .next()
            .context("missing minimum compatible version")?
            .parse()?;
        let (mut notes, mut rollback) = (None, None);
        while let Some(flag) = args.next() {
            let value = args.next().context("expected a value")?.to_owned();
            match flag {
                "--notes-url" if notes.is_none() => notes = Some(value),
                "--rollback-to-sha256" if rollback.is_none() => rollback = Some(value),
                _ => bail!("invalid or repeated manifest option: {flag}"),
            }
        }
        let release = create_update_manifest(first, version, minimum, notes, rollback)?;
        println!("Created fork-update.json. Distribute its SHA-256 independently.");
        show(&release);
        return Ok(());
    }
    let pair = matches!(mode, "plan" | "prepare");
    ensure!(mode == "check" || pair, "unknown command: {mode}");
    let target = if pair {
        Path::new(args.next().context("missing target directory")?)
    } else {
        first
    };
    let (mut pin, mut current_pin, mut tag) = (None, None, None);
    let mut allow_downgrade = false;
    let mut work = None;
    while let Some(flag) = args.next() {
        match flag {
            "--sha256" if pin.is_none() => {
                pin = Some(args.next().context("expected target SHA-256")?)
            }
            "--current-sha256" if pair && current_pin.is_none() => {
                current_pin = Some(args.next().context("expected installed release SHA-256")?)
            }
            "--allow-downgrade" if pair && !allow_downgrade => allow_downgrade = true,
            "--work" if mode == "prepare" && work.is_none() => {
                work = Some(Path::new(args.next().context("missing work directory")?))
            }
            "--expected-tag" if !pair && tag.is_none() => {
                tag = Some(args.next().context("expected tag")?)
            }
            _ => bail!("invalid or repeated option: {flag}"),
        }
    }
    if mode == "prepare" {
        ensure!(
            pin.is_some(),
            "prepare requires an independently trusted --sha256"
        );
        let work = work.context("prepare requires a new --work directory")?;
        gb_core::separate_from_input(first, work)?;
        gb_core::separate_from_input(target, work)?;
        ensure!(!work.try_exists()?, "work directory already exists");
    }
    let current = if pair && (first != target || current_pin != pin) {
        Some(
            verify_update_package(first, current_pin)
                .context("previous release verification failed")?,
        )
    } else {
        None
    };
    // Verify the package the installer will open last, including on prepare.
    let next = verify_update_package(target, pin).context("target release verification failed")?;
    ensure!(
        tag.is_none_or(|t| t == next.manifest().release_id && next.manifest().version > 1),
        "requested fork tag does not match the fork manifest"
    );
    if !pair {
        show(&next);
        return Ok(());
    }
    let previous = current.as_ref().unwrap_or(&next);
    check_upgrade_compatibility(previous, &next, allow_downgrade)?;
    let changed = previous.changed_partitions(&next);
    println!("Previous package (not a live device measurement):");
    show(previous);
    println!("Target package:");
    show(&next);
    println!(
        "Changed templates ({}/9): {}",
        changed.len(),
        if changed.is_empty() {
            "none".to_owned()
        } else {
            changed.join(", ")
        }
    );
    println!(
        "EDL handles all nine slot-A images. Preserved: userdata, persist, metadata, modem and slot B. This channel refuses donor OTAs."
    );
    if mode == "prepare" {
        ensure!(
            previous.is_pinned(),
            "prepare requires --current-sha256 for a previous fork release"
        );
        ensure!(
            !changed.is_empty(),
            "no template changes; refusing unnecessary device preparation"
        );
    } else {
        println!(
            "Dry run after preparation (no USB): ./scripts/install/install.sh flash --work WORK_DIR --serial UFS_SERIAL"
        );
    }
    Ok(())
}
