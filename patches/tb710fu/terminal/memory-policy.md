# Terminal memory: 2 GiB today, 4 GiB on 12 GB units

The original Terminal asks for 4096 MiB. R2 can back only 2048 MiB, so the
runtime adapter rewrites the request. This document covers when the adapter may
keep 4096 MiB, and the paired kernel, VMM and shim changes that make that safe.

**State:** the adapter policy is implemented. The kernel, VMM and shim changes
are draft patches. They have passed host models only: no kernel or crosvm tree
was built, no device was contacted, and 4 GiB has never booted. With the current
R2 backend, every unit still gets 2048 MiB.

## Policy

| Host `MemTotal` | Reserve pool reported by the kernel | Terminal RAM |
| --- | --- | --- |
| Missing, malformed or duplicated | Not queried | 2048 MiB |
| Below 10 GiB (all 8 GB units) | Not queried | 2048 MiB |
| 10 GiB or more | No report: R2 kernel, no node, access denied | 2048 MiB |
| 10 GiB or more | Smaller than 4096 MiB, or inconsistent | 2048 MiB |
| 10 GiB or more | 4096 MiB, but fewer than 2045 free 2 MiB pages | 2048 MiB |
| 10 GiB or more | 4096 MiB with at least 2045 free 2 MiB pages | 4096 MiB |

- Only `crosvm_debian` with exactly `--mem=4096` consults the policy. An explicit
  2048 stays 2048. Diagnostic probes and unrelated VMs are unchanged. Sizes in
  between are still refused, because the kernel accepts only fixed windows.
- The kernel command line is not an input. R2 rejects `gb_vm_pool_mib=4096` and
  leaves the pool disabled, so the option does not prove that a pool exists.
- The report comes from a new read-only ioctl, `GHSM_QUERY_RAM_POOL`
  (`0xc0204719`), which the draft kernel adds. R2 answers `ENOTTY`.
- The adapter logs the outcome:
  `reset_default_memory_mib=4096 effective_memory_mib=<n> policy=tb710fu reason=<word>`.

Code: `crates/gb-boot-logger/examples/support/terminal_memory.rs`.

## Every 2 GiB limit

Guest RAM is a boot region (4 MiB), a handoff region (2 MiB) and the shared
runtime window. For 4096 MiB the window is 4090 MiB, or 2045 pages of 2 MiB.

| Layer | Limit | Draft |
| --- | --- | --- |
| `gb-ram-pool.c` `gb_pool_size` | `gb_vm_pool_mib` above 2048 disables the pool | Accept up to 4096 |
| `gb-ram-pool.c` `gb_pool_init` | A pool above half of RAM is disabled | Fall back to 2048 first |
| `gb-ram-pool.c` `gb_gunyah_pool_control` | Windows of 506 or 2042 MiB | Add 4090 MiB |
| `gb-runtime-share.c` bind and pin ioctls | Windows of 506 or 2042 MiB | Add 4090 MiB |
| `gb-runtime-share.c` `GB_SHARE_VM_BYTES` | 2 GiB + 64 MiB shared per VM | 4 GiB + 64 MiB, only for the VM holding a pinned 4090 MiB window |
| `gb-runtime-share.c` `GB_SHARE_MAX_BYTES` | 2 GiB per parcel | Unchanged; parcels are 64 MiB |
| `gb-runtime-share.c` span budgets | 512 per parcel, 4096 per VM | Unchanged; at most 32 and 2045 are needed |
| crosvm `ram_pool.rs` `WINDOWS` | 506 or 2042 MiB | Add 4090 MiB |
| crosvm `ram_pool.rs` `MAX_PAGES` | Reports above 1024 pages are invalid | 2048 |
| crosvm `runtime_parcel_plan.rs` | Window up to 2 GiB | 4 GiB; one parcel stays within 2 GiB |
| crosvm `pin.rs` `pin_required` | 2 GiB | Unchanged; the pool path pins through the VM driver |
| crosvm pre-pin gate | Exactly 2042 MiB | Unchanged; diagnostic probe only |
| Shim `main.rs` | Accepts up to 2 GiB in total | 4 GiB, from a constant shared with crosvm |
| Shim ABI v4 `SHIM_MAX_PARCELS` | 1024 parcels | Unchanged |
| `crosvm_memory_adapter.rs` | Exactly 2048 MiB | Unchanged; the runtime adapter handles `crosvm_debian` first |

The parcel limit needs no new ABI. 64 parcels of 64 MiB cover the window, and
dense 2 MiB pages use at most 32 of each parcel's 512 spans, so parcels do not
split. If they did, 1024 slots still cover an average of 4 MiB per parcel. Full
2 MiB scatter would need 2045 parcels, and the planner refuses that.

## Drafts

| File | Applies to |
| --- | --- |
| `../kernel/gunyah-terminal-4g.patch` | Kernel tree, after `gunyah-vm-window-pin.patch` and `gunyah-quiescent-anon-reclaim.patch` |
| `../crosvm/terminal-4g.patch` | crosvm tree with `droidvm-shim`, after `vm-owned-window-pin.patch` and `streamed-parcel-acceptance-v4.patch` |
| `../kernel/gunyah-terminal-4g-model.patch` | This repository's `tests/`, when the kernel draft is adopted |

`terminal-4g-source.json` pins their input and output hashes. The retained
sources beside the drafts still describe R2, so existing checks are unaffected.

The shim's `main.rs` is not in this repository. Its one-line hunk was built from
the lines that the v4 patch shows; check it against the real file.

## Rollout order

**Install the VMM, shim and adapter before the kernel, or together with it.**

| Kernel | crosvm and shim | Result |
| --- | --- | --- |
| R2 | R2 | 2048 MiB |
| R2 | Draft | 2048 MiB |
| Draft, 4096 pool | Draft | 4096 MiB on 12 GB, 2048 MiB on 8 GB |
| Draft, 4096 pool on 12 GB | R2 | **Terminal does not start, even with 2048 MiB** |

In the last case the R2 VMM sees 2048 held pages, above its 1024-page bound, and
refuses the report before sharing any memory.

1. Apply the crosvm draft. Rebuild crosvm **and** the shim from the same tree.
2. Apply the kernel draft and rebuild with the matching vendor modules.
3. Repack the boot image with `gb_vm_pool_mib = "4096"` in `cmdline_append`.
   Start from an image without that option; `gb-boot` will not replace it.
4. On adoption, replace the retained sources and hashes, apply the model patch,
   and update `reservation_max_mib` and the 2 GiB statements in the READMEs.

To roll back, boot the previous kernel. The adapter then selects 2048 MiB.

## Check on a device before calling 4 GiB supported

1. **Kernel log:** `gb-ram-pool-v1: ready target=2048 avail=2048`. Below 2045,
   boot-time fill fell short and Terminal stays at 2 GiB.
2. **Adapter log:** `reason=host_and_pool_qualified`. `host_memory_unknown` means
   the VMM domain cannot read `/proc/meminfo`; `pool_unreported` on the new
   kernel means it cannot query the node. The policy change for either is not
   part of these drafts.
3. **Guest layout:** RAM now extends past the 4 GiB guest-physical boundary.
   Confirm that crosvm places its high PCI window above it, and that the pVM
   firmware accepts the resulting device tree.
4. **Locked memory:** the window is counted once for the VM pin and once for its
   parcels, about 8 GiB in total. Confirm that the VMM's `RLIMIT_MEMLOCK` allows it.
5. **Firmware:** 4 GiB of parcels accepted within the VMM's 180-second deadline,
   then `free -m` and a memory-touching workload inside Debian.
6. **Restart:** stop and start Terminal several times. An immediate restart can
   fall back to 2 GiB (`pool_pages_unavailable`) while pages return to the pool.
7. **Android under pressure:** the pool is reserved from boot, whether or not
   Terminal runs. A 12 GB unit keeps about 7 GiB for Android. Check app and
   low-memory-killer behavior before making this the default.
8. **8 GB unit, same boot image:** `exceeds half of RAM; using 2048 MiB`, and
   Terminal works as on R2.

## Host checks

```sh
cargo test --locked -p gb-boot-logger --test terminal_memory_4g   # Linux
cargo test --locked -p gb-boot-logger --example crosvm_runtime_adapter
cargo test --locked -p gb-compat
```

The first command applies the drafts exactly, runs the patched crosvm modules'
own tests, runs the patched ioctl driver in the extended fault model, and runs
the patched pool driver with its real reserve core on modeled 8 GB and 12 GB
units. The pool driver's report then drives the adapter policy.
