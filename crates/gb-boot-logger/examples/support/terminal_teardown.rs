//! Read-only admission for the original Terminal. Never create a VM to probe
//! the slot, replay exec or retry a potentially transferred memory parcel.
use crate::terminal_memory;
use std::{
    fs::File,
    io,
    os::fd::AsRawFd,
    time::{Duration, Instant},
};

/// GHSM_CHECK_RAM_POOL = _IO(0x47, 0x1a). No VM descriptor or payload.
const CHECK_RAM_POOL: u32 = 0x471a;
const BASE_PAGES: u32 = (terminal_memory::BASE_MIB - 6) / 2;
const DEFAULT_MS: u64 = 5_000;
const MAX_MS: u64 = 10_000;
const MAX_RETRIES: u32 = 192;
const TIMEOUT: &str = "teardown_drain=timeout";

fn check_slot() -> io::Result<()> {
    let node = File::open("/dev/gunyah_share")?;
    // SAFETY: the owned descriptor is live, and this ioctl has no pointer
    // argument. The descriptor is closed before a sleep or the VMM exec.
    match unsafe { libc::ioctl(node.as_raw_fd(), CHECK_RAM_POOL as _, 0 as libc::c_ulong) } {
        0 => return Ok(()),
        -1 => {
            let err = io::Error::last_os_error();
            if err.raw_os_error() != Some(libc::ENOTTY) {
                return Err(err);
            }
        }
        _ => return Err(io::ErrorKind::InvalidData.into()),
    }

    // The earlier 4 GiB draft exposes counts but no binding bit. Only a
    // recoverable shortage is evidence of drain. Boot underfill cannot heal
    // by waiting. Stock R2 lacks both ioctls and keeps the original path.
    let info = terminal_memory::query_pool(&node)?;
    if !info.valid() {
        return Err(io::ErrorKind::InvalidData.into());
    }
    if info.held_2m < BASE_PAGES {
        return Err(io::Error::from_raw_os_error(libc::ENOSPC));
    }
    if info.available_2m < BASE_PAGES {
        return Err(io::Error::from_raw_os_error(libc::EBUSY));
    }
    Ok(())
}

fn budget_ms(value: Option<&str>) -> u64 {
    value
        .filter(|v| v.bytes().all(|b| b.is_ascii_digit()))
        .and_then(|v| v.parse().ok())
        .unwrap_or(DEFAULT_MS)
        .min(MAX_MS)
}

/// A separate retry ceiling bounds even a stalled clock. The minimum delay
/// after the first three retries is 64 ms, so the deadline normally wins.
pub(super) fn wait_for_drain(
    mut check: impl FnMut() -> io::Result<()>,
    budget: Duration,
    elapsed: impl Fn() -> Duration,
    mut sleep: impl FnMut(Duration),
    seed: u32,
) -> Result<u32, &'static str> {
    for retries in 0..=MAX_RETRIES {
        if retries != 0 && elapsed() > budget {
            break;
        }
        let err = match check() {
            Ok(()) => return Ok(retries),
            Err(err) => err.raw_os_error(),
        };
        match err {
            Some(libc::EBUSY) => {}
            Some(libc::ENOSPC) => return Err("teardown_drain=insufficient_pool"),
            // Lack of a probe on the first observation is compatible with
            // older firmware. Losing it after observing busy is not a drain.
            Some(libc::ENOENT | libc::ENOTTY | libc::EOPNOTSUPP | libc::EACCES | libc::EPERM)
                if retries == 0 =>
            {
                return Ok(0);
            }
            _ => return Err("teardown_drain=query_failed"),
        }
        let remaining = budget.saturating_sub(elapsed());
        if remaining.is_zero() || retries == MAX_RETRIES {
            break;
        }
        // Stagger concurrent launches without entropy devices in the sandbox.
        let base = 8_u32 << retries.min(3);
        let jitter = seed.wrapping_add(retries).wrapping_mul(0x9e37_79b9) % base;
        sleep(remaining.min(Duration::from_millis(u64::from(base + jitter))));
    }
    Err(TIMEOUT)
}

pub(super) fn before_exec(log: impl FnOnce(&str)) -> Result<(), &'static str> {
    let budget = budget_ms(std::env::var("GB_TERMINAL_TEARDOWN_MS").ok().as_deref());
    let start = Instant::now();
    let retries = wait_for_drain(
        check_slot,
        Duration::from_millis(budget),
        || start.elapsed(),
        std::thread::sleep,
        std::process::id(),
    )?;
    if retries != 0 {
        log(&format!(
            "gb-runtime-adapter: teardown_drain=drained retries={retries} elapsed_ms={}",
            start.elapsed().as_millis()
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_bad_budget_cannot_remove_the_deadline() {
        for value in [
            None,
            Some(""),
            Some("+7"),
            Some("-1"),
            Some("0.5"),
            Some("18446744073709551616"),
        ] {
            assert_eq!(budget_ms(value), DEFAULT_MS);
        }
        assert_eq!(budget_ms(Some("0")), 0);
        assert_eq!(budget_ms(Some("45")), 45);
        assert_eq!(budget_ms(Some("9999999")), MAX_MS);
    }
}
