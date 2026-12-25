//! Host-RAM and backend-pool policy for the original Terminal's 4 GiB request.
//! Both inputs are read-only. Every missing, malformed or short answer keeps
//! the 2048 MiB allocation that R2 already uses.
//!
//! The kernel command line is deliberately not an input: R2 rejects
//! `gb_vm_pool_mib=4096` and leaves the pool disabled, so a request there does
//! not prove a usable pool. Only the running driver's own report does.
use std::{fs::File, io, io::Read, os::unix::io::AsRawFd};

pub const BASE_MIB: u32 = 2048;
pub const LARGE_MIB: u32 = 4096;
/// Guest RAM minus the 4 MiB boot and 2 MiB handoff regions.
pub const LARGE_WINDOW: u64 = 4090 << 20;
/// `_IOWR(0x47, 0x19, struct ghsm_ram_pool_info)`; R2 answers ENOTTY.
pub const QUERY_RAM_POOL: u32 = 0xc020_4719;

/// 12 GB units report about 11 GiB of MemTotal, 8 GB units always below 8 GiB.
const LARGE_HOST_KIB: u64 = 10 << 20;
/// Larger totals are not plausible for this device; treat them as malformed.
const MAX_HOST_KIB: u64 = 1 << 30;
const MAX_MEMINFO_BYTES: u64 = 16 * 1024;
const WINDOWS: [u64; 4] = [0, 506 << 20, 2042 << 20, LARGE_WINDOW];
const LARGE_POOL_2M: u32 = LARGE_MIB / 2;

/// Wire layout of the paired kernel's `struct ghsm_ram_pool_info`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct PoolInfo {
    pub flags: u32,
    pub capacity_2m: u32,
    pub available_2m: u32,
    pub held_2m: u32,
    pub max_window: u64,
    pub reserved: u64,
}
const _: () = assert!(std::mem::size_of::<PoolInfo>() == 32);

impl PoolInfo {
    pub(super) fn valid(self) -> bool {
        self.flags == 0
            && self.reserved == 0
            && WINDOWS.contains(&self.max_window)
            && self.available_2m <= self.held_2m
            && self.held_2m <= self.capacity_2m
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Decision {
    pub four_gib: bool,
    /// Fixed vocabulary, safe to log.
    pub reason: &'static str,
}

impl Decision {
    pub fn mib(self) -> u32 {
        if self.four_gib { LARGE_MIB } else { BASE_MIB }
    }
}

fn keep_base(reason: &'static str) -> Decision {
    Decision {
        four_gib: false,
        reason,
    }
}

/// Exactly one canonical `MemTotal: <decimal> kB` record, or nothing.
pub fn mem_total_kib(text: &str) -> Option<u64> {
    let mut records = text.lines().filter_map(|l| l.strip_prefix("MemTotal:"));
    let record = records.next()?;
    if records.next().is_some() {
        return None;
    }
    let mut words = record.split_ascii_whitespace();
    let (value, unit) = (words.next()?, words.next()?);
    if unit != "kB" || words.next().is_some() {
        return None;
    }
    let kib: u64 = value.parse().ok()?;
    (kib.to_string() == value && (1..=MAX_HOST_KIB).contains(&kib)).then_some(kib)
}

/// `pool` runs only for a large enough host, so 8 GB units never open the node.
pub fn decide(host_kib: Option<u64>, pool: impl FnOnce() -> io::Result<PoolInfo>) -> Decision {
    match host_kib {
        None => return keep_base("host_memory_unknown"),
        Some(kib) if kib < LARGE_HOST_KIB => return keep_base("host_below_10_gib"),
        Some(_) => {}
    }
    let Ok(info) = pool() else {
        return keep_base("pool_unreported");
    };
    if !info.valid() {
        return keep_base("pool_report_invalid");
    }
    if info.capacity_2m < LARGE_POOL_2M || info.max_window != LARGE_WINDOW {
        return keep_base("pool_below_4096_mib");
    }
    // Boot-time fill may fall short, and a closed VM returns pages with a delay.
    if u64::from(info.available_2m) < LARGE_WINDOW >> 21 {
        return keep_base("pool_pages_unavailable");
    }
    Decision {
        four_gib: true,
        reason: "host_and_pool_qualified",
    }
}

fn read_meminfo() -> Option<String> {
    let mut text = String::new();
    let file = File::open("/proc/meminfo").ok()?;
    file.take(MAX_MEMINFO_BYTES + 1)
        .read_to_string(&mut text)
        .ok()?;
    (text.len() as u64 <= MAX_MEMINFO_BYTES).then_some(text)
}

pub(super) fn query_pool(node: &File) -> io::Result<PoolInfo> {
    let mut info = PoolInfo::default();
    // SAFETY: info is the exact 32-byte in/out record; node is an owned live fd.
    let result = unsafe { libc::ioctl(node.as_raw_fd(), QUERY_RAM_POOL as _, &mut info) };
    match result {
        0 => Ok(info),
        -1 => Err(io::Error::last_os_error()),
        _ => Err(io::ErrorKind::InvalidData.into()),
    }
}

pub fn probe() -> Decision {
    decide(read_meminfo().as_deref().and_then(mem_total_kib), || {
        query_pool(&File::open("/dev/gunyah_share")?)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const HOST_8: u64 = 7_700_000;
    const HOST_12: u64 = 11_600_000;
    const POOL_4G: PoolInfo = PoolInfo {
        flags: 0,
        capacity_2m: 2048,
        available_2m: 2048,
        held_2m: 2048,
        max_window: LARGE_WINDOW,
        reserved: 0,
    };

    #[test]
    fn only_a_large_host_with_a_full_large_pool_gets_4_gib() {
        let granted = decide(Some(HOST_12), || Ok(POOL_4G));
        assert_eq!(
            (granted.mib(), granted.reason),
            (4096, "host_and_pool_qualified")
        );
        let r2 = PoolInfo {
            capacity_2m: 1024,
            available_2m: 1024,
            held_2m: 1024,
            max_window: 2042 << 20,
            ..POOL_4G
        };
        let kept = decide(Some(HOST_12), || Ok(r2));
        assert_eq!((kept.mib(), kept.reason), (2048, "pool_below_4096_mib"));
        // R2's driver has no such command, and other builds have no node.
        for errno in [libc::ENOTTY, libc::ENOENT, libc::EACCES, libc::EOPNOTSUPP] {
            let kept = decide(Some(HOST_12), || Err(io::Error::from_raw_os_error(errno)));
            assert_eq!((kept.mib(), kept.reason), (2048, "pool_unreported"));
        }
    }

    #[test]
    fn small_or_unknown_hosts_never_query_the_pool() {
        for (host, reason) in [
            (None, "host_memory_unknown"),
            (Some(1), "host_below_10_gib"),
            (Some(HOST_8), "host_below_10_gib"),
            (Some(8 << 20), "host_below_10_gib"),
            (Some((10 << 20) - 1), "host_below_10_gib"),
        ] {
            let kept = decide(host, || panic!("pool queried"));
            assert_eq!((kept.mib(), kept.reason), (2048, reason));
        }
        assert!(decide(Some(10 << 20), || Ok(POOL_4G)).four_gib);
    }

    #[test]
    fn pool_boundaries_and_impossible_reports_keep_2_gib() {
        // 2045 pages are the whole 4090 MiB window; three may be in use.
        let exact = PoolInfo {
            available_2m: 2045,
            ..POOL_4G
        };
        assert!(decide(Some(HOST_12), || Ok(exact)).four_gib);
        for (info, reason) in [
            (
                PoolInfo {
                    available_2m: 2044,
                    ..POOL_4G
                },
                "pool_pages_unavailable",
            ),
            (
                PoolInfo {
                    max_window: 2042 << 20,
                    ..POOL_4G
                },
                "pool_below_4096_mib",
            ),
            (
                PoolInfo {
                    capacity_2m: 2047,
                    available_2m: 2047,
                    held_2m: 2047,
                    ..POOL_4G
                },
                "pool_below_4096_mib",
            ),
            (PoolInfo::default(), "pool_below_4096_mib"),
            (
                PoolInfo {
                    flags: 1,
                    ..POOL_4G
                },
                "pool_report_invalid",
            ),
            (
                PoolInfo {
                    reserved: 1,
                    ..POOL_4G
                },
                "pool_report_invalid",
            ),
            (
                PoolInfo {
                    held_2m: 2047,
                    ..POOL_4G
                },
                "pool_report_invalid",
            ),
            (
                PoolInfo {
                    held_2m: 2049,
                    ..POOL_4G
                },
                "pool_report_invalid",
            ),
            (
                PoolInfo {
                    max_window: LARGE_WINDOW + 4096,
                    ..POOL_4G
                },
                "pool_report_invalid",
            ),
        ] {
            let kept = decide(Some(HOST_12), || Ok(info));
            assert_eq!((kept.mib(), kept.reason), (2048, reason), "{info:?}");
        }
    }

    #[test]
    fn meminfo_requires_one_canonical_plausible_total() {
        assert_eq!(
            mem_total_kib("MemTotal:       11600000 kB\nMemFree:  1 kB\n"),
            Some(HOST_12)
        );
        for text in [
            "",
            "MemFree: 11600000 kB\n",
            "XMemTotal: 11600000 kB\n",
            " MemTotal: 11600000 kB\n",
            "MemTotal:\n",
            "MemTotal: 11600000\n",
            "MemTotal: 11600000 KB\n",
            "MemTotal: 11600000 MB\n",
            "MemTotal: 11600000 kB extra\n",
            "MemTotal: +11600000 kB\n",
            "MemTotal: 011600000 kB\n",
            "MemTotal: -1 kB\n",
            "MemTotal: 0x1000000 kB\n",
            "MemTotal: 11600000.0 kB\n",
            "MemTotal: 0 kB\n",
            "MemTotal: 1073741825 kB\n",
            "MemTotal: 18446744073709551616 kB\n",
            "MemTotal: 11600000 kB\nMemTotal: 11600000 kB\n",
        ] {
            assert_eq!(mem_total_kib(text), None, "{text:?}");
        }
    }
}
