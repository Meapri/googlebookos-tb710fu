# Phase 3-B: TB710FU Adaptation Delta Map & `mica` (`301.R2+`) Rebase Specification

**Target device:** Lenovo Yoga Tab TB710FU (SM8650Q / `pineapple`, 8 GB / 12 GB RAM, stock base `Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/ZUI_17.5.04.059_260327_ROW:user/release-keys`, vendor Android 14 / SDK 34 / `plat_sepolicy_vers` `34.0`)
**Current donor baseline:** `Dell/mica/mica:17/CL3B.260622.276.R2/16560795:user/release-keys` (`alpha1-r2-device`, release ID `googlebookos-tb710fu-alpha1-r2-device-20261021`, commit `ced44f9a0af0f3fd9057476953ad5c09092543d9`)
**Target donor rebase:** Official `mica` `17.CL3B.260622.301.R2`+ Googlebook OS donor build
**Audit methodology:** Every path, byte count, mode, UID/GID, Linux capability, SELinux context, AVB descriptor, and SHA-256 below was extracted directly from the read-only `alpha1-r2-device` images (`system.img.gz`, `product.img.gz`, `system_ext.img.gz`, `boot.img.gz`, `init_boot.img.gz`, `vendor_boot.img.gz`, `vendor.img.gz`, `vbmeta.img.gz`, `vbmeta_system.img.gz`) and cross-referenced against the repository crates (`gb-build`, `gb-framework`, `gb-boot`, `gb-avb`, `gb-compat`, `gb-selinux`, `gb-vintf`, `gb-image`, `gb-firmware`, `gb-boot-logger`), `patches/`, and `scripts/pack-custom-r2.sh`.

---

## Executive Summary & Critical Rebase Findings

1. **Clean three-partition split:** All donor userspace changes live in `system` (1 modified file), `product` (1 added APK), and `system_ext` (heavy adaptation layer: 115 `mtime=0` inodes + 20 stock-imported/in-place-patched `mtime=1230768000` files). Hardware partitions (`boot`, `init_boot`, `vendor_boot`, `vendor`, plus preserved `odm`, `dtbo`, `system_dlkm`, `vendor_dlkm`, `pvmfw`, `recovery`) stay TB710FU-based and have **zero version dependency** on `276.R2` vs `301.R2+`.
2. **Critical `301.R2+` Breakage #1 — `gb-terminal-mount` pins exact donor `com.android.virt.apex` digests:** At `post-fs-data`, `/system_ext/bin/gb-terminal-mount enable-runtime` verifies the exact size and SHA-256 of `/apex/com.android.virt/bin/crosvm` (`13417312`, `cc9f1e31...`) and `crosvm_minimal` (`6260984`, `a4cf07e0...`) *before* bind-mounting `/system_ext/gb-virt-bin-runtime-v1`. If `301.R2+` updates `com.google.android.virt.apex`, `gb-terminal-mount` will fail shut unless recompiled with `301.R2`'s `FULL`/`MINIMAL` pins AND the 9 sibling binaries in `/system_ext/gb-virt-bin-runtime-v1/` are refreshed from `301.R2`'s `com.google.android.virt.apex`.
3. **Critical `301.R2+` Breakage #2 — `gb-qesdsys` private `libandroid_runtime.so` and stale `273.R1` fingerprints:**
   - `/system_ext/lib64/gb-qesdsys/libandroid_runtime.so` is a 17-byte patched copy of donor `libandroid_runtime.so` (`dalvik.vm.usejit\0` → `dalvik.vm.gbjit\0\0`). It MUST be re-derived from `301.R2`'s `system/lib64/libandroid_runtime.so` to match `301.R2`'s ART/JNI ABI.
   - **Audit bug discovered in R2:** `/system_ext/etc/init/gb-tb710fu-qesdsys-host.rc`, `/system_ext/bin/gb-qesdsys`, and `/system_ext/etc/init/gb-tb710fu-vendor-seccomp-compat.rc` STILL contain a hardcoded `273.R1` fingerprint (`Dell/mica/mica:17/CL3B.260622.273.R1/16471258:user/release-keys`), so their `on property:ro.build.fingerprint=...` triggers never even fired on `276.R2`. The rebase script MUST template the actual target `301.R2+` `ro.product.build.fingerprint`.
4. **Critical `301.R2+` Breakage #3 — `product.img.gz` 2.0 GB packager ceiling:** Partition headroom in `super` is ample (`system`: 6.26 GiB free, `product`: 1.24 GiB free, `system_ext`: 237.4 MiB free, expandable to ~340+ MiB by dropping 172 MiB of superseded R2 probe bundles). However, `crates/gb-build/src/rom_release.rs` and `scripts/pack-custom-r2.sh` enforce a hard `2,000,000,000`-byte cap on each `.img.gz` asset, and R2 `product.img.gz` is already **1,652,540,529 bytes (1.65 GB)** — leaving only **347 MB compressed headroom**.
5. **Critical `301.R2+` Check #4 — `googlebook-port-serviceability-client.jar` & `GooglebookPortMainUser.apk`:** `crates/gb-framework/src/serviceability_client.rs` pins exact SHA-256 of the stock `vendor.google.libraries.desktop.serviceability` JAR (`5e4d4c63...`). If `301.R2+` changes that JAR or `framework-res.apk`'s `config_experimental_designateMainUser`, those builders must be re-validated or re-run against `301.R2`.
6. **AVB `vbmeta_system` properties & `pvmfw` preservation:** Rebuilding `vbmeta_system` for `301.R2+` MUST preserve TB710FU's untouched `pvmfw` hash descriptor and `com.android.build.pvmfw.fingerprint` while replacing `com.android.build.{system,product,system_ext}.{fingerprint,os_version,security_patch}` from `301.R2+` (`gb-avb`'s `require_build_properties` guard enforces this).

---

## 1. Exact Inventory of TB710FU Customizations on Top of Stock `mica` (`276.R2`)

### 1.1 `system` Partition (`system.img.gz`)

- **Partition geometry:** `7,731,982,336` bytes (`7,373.79 MiB`), EROFS 4 KiB blocks, `build_time=1230768000` (2009-01-01 00:00:00 UTC), EROFS payload `1,112,113,152` bytes (`271,512` blocks), 3,189 total inodes (all 3,189 have `mtime=1230768000`).
- **Base `alpha1-r2-device` delta (exact — 1 file modified):**

| Image Path | Kind | Mode / Owner / SELinux | R2 Size / SHA-256 | Exact Delta vs Stock `mica` `276.R2` | Source / Generator |
| --- | --- | --- | --- | --- | --- |
| `/system/etc/vintf/compatibility_matrix.device.xml` | Modified XML | `0644` `0:0` `u:object_r:system_file:s0` | `63,483` B `13aafc5150be367e4ea327d201c87b680116b25a037b5980e42d81df75832c96` | Appends 12 stock TB710FU HAL groups (L1927–L2107) + 3 vendor AIDL extension overrides (L2109–L2113) before `</compatibility-matrix>` | `crates/gb-vintf/src/merge.rs` + `patches/mica-lenovo-tb710fu-context-integration.toml` |

**Appended HAL entries in `/system/etc/vintf/compatibility_matrix.device.xml` (lines 1927–2113):**
- From stock TB710FU `system_a/system/etc/vintf/compatibility_matrix.device.xml`:
  1. `android.hardware.media.c2` (HIDL `1.0`, `1.1`, `1.2` + AIDL `IComponentStore/{default,dolby,software}`)
  2. `vendor.dolby.dvs` (AIDL `IDvs/default`)
  3. `vendor.dolby.hardware.dms` (HIDL `2.0` `IDms/default`)
  4. `vendor.lenovo.hardware.battery` (HIDL `1.0,2.0,3.0` + AIDL `1-3` `IBattery/default`)
  5. `vendor.lenovo.hardware.display` (HIDL `1.0` + AIDL `3` `IDisplay/default`)
  6. `vendor.lenovo.hardware.factory` (HIDL `1.0-1` + AIDL `2` `IFactory/default`)
  7. `vendor.lenovo.hardware.hyperschedule` (AIDL `IHyperschedule/default`)
  8. `vendor.lenovo.hardware.keyboard` (AIDL `2` `IKeyboard/default`)
  9. `vendor.lenovo.hardware.misc` (HIDL `1.0` + AIDL `IMisc/default`)
  10. `vendor.lenovo.hardware.performance` (HIDL `1.0` + AIDL `IPerformance/default`)
  11. `vendor.lenovo.hardware.touchscreen` (HIDL `1.0-1` + AIDL `1-2` `ITouchscreen/default`)
  12. `vendor.lenovo.hardware.usb` (HIDL `1.0` + AIDL `IUsb/default`)
- From TB710FU `vendor_a/etc/vintf/manifest/*.xml` (`device_extensions`):
  13. `vendor.lenovo.hardware.battery` AIDL v5 `IBattery/default`
  14. `vendor.lenovo.hardware.hyperschedule` AIDL v2 `IHyperschedule/default`
  15. `vendor.lenovo.hardware.touchscreen` AIDL v3 `ITouchscreen/default`

- **Verified UNMODIFIED in `alpha1-r2-device` `system`:**
  - `/system/build.prop` (`7,546` B, SHA-256 `6278498a...`): untouched stock `mica` `276.R2` (`ro.build.version.sdk=37`, `sdk_full=37.1`, `security_patch=2026-09-01`, `ro.system.build.fingerprint=Android/desktop_system/desktop:17/CL3B.260622.276.R2/16560795:user/release-keys`).
  - `/system/etc/selinux/*`: ALL files untouched (`plat_sepolicy.cil` 3,367,377 B, `mapping/34.0.cil` 156,771 B, `mapping/34.0.compat.cil` 1,491 B, `plat_file_contexts`, `plat_hwservice_contexts`, `plat_service_contexts`, `plat_property_contexts`, `plat_seapp_contexts`, `plat_sepolicy_genfs_{202504,202604,202704}.cil`, `plat_sepolicy_and_mapping.sha256` = `344a39b0...`).
  - `/system/bin/hwservicemanager`: stock AOSP/mica symlink `-> /system/system_ext/bin/hwservicemanager` (39 B, `0o120755`, `0:2000`).
  - `/system/apex/*`: all 37 stock `mica` APEX packages intact (including `com.google.android.virt.apex` and `com.google.android.bt.apex`).
  - `/system/etc/init/*`: stock `gscd.rc`, `timberslide.rc`, `update_engine.rc` kept intact (`gscd` and `timberslide` are overridden via `system_ext` `.rc` files).

- **Optional Phase-2 Fork Layer (`scripts/pack-custom-r2.sh`, NOT in base R2):**
  - `--with-peripherals`: adds `/system/usr/keylayout/Vendor_17ef_Product_6271.kl`, `/system/usr/keylayout/Vendor_17ef_Product_61a1.kl` (rendered from donor `/system/usr/keylayout/Generic.kl` via `patches/tb710fu/peripherals/render.py`), and `/system/usr/idc/Vendor_17ef_Product_6271.idc` (`device.internal = 0`).
  - `--block-donor-ota`: patches `/system/etc/init/update_engine.rc` (removes `on property:ro.boot.slot_suffix=*` / `enable update_engine`) and `/system/build.prop` (`software_update_preference_visibility=true` → `false`).
  - *Draft/unwired:* `patches/tb710fu/stability/01-mmd-kernel-features.patch` and `02-mmd-row-size.patch`.

---

### 1.2 `product` Partition (`product.img.gz`)

- **Partition geometry:** `3,248,455,680` bytes (`3,097.97 MiB`), EROFS 4 KiB blocks, `build_time=1230768000`, EROFS payload `1,923,616,768` bytes (`469,633` blocks), 761 total inodes (`760` stock `mtime=1230768000`, `1` added `mtime=0`).
- **Base `alpha1-r2-device` delta (exact — 1 file added):**

| Image Path | Kind | Mode / Owner / SELinux | R2 Size / SHA-256 | Purpose & Build Origin |
| --- | --- | --- | --- | --- |
| `/overlay/GooglebookPortMainUser.apk` | Added RRO APK (`mtime=0`) | `0644` `0:0` `u:object_r:system_file:s0` | `8,339` B `40e22dcbaba7ac72299b6c757b020f2e0d4628dc7a092fc86427546fbd7cce8e` | Static RRO (`targetPackage="android"`, `isStatic="true"`, `priority="999"`) setting `<bool name="config_experimental_designateMainUser">true</bool>` for HSUM main-user designation. Built & v2-signed via `crates/gb-framework/src/rro.rs` against donor `framework-res.apk`. |

- **Verified UNMODIFIED in `alpha1-r2-device` `product`:**
  - `/etc/build.prop` (`11,109` B, SHA-256 `0688ac46882f7d9fc7e0004b68530c5b88405cc9c52e95e3ead61c4720d5c841`): pure stock `mica` `276.R2`.
  - `/etc/selinux/*`: all 16 files pure stock `mica` (`0` TB710FU additions; `mapping/34.0.cil` is stock 801 B).
  - `/etc/permissions/*`, `/etc/sysconfig/*`, `/etc/vintf/compatibility_matrix.xml`, `/apex/com.google.android.gmssystem.prodvic.apex`: pure stock `mica`.

- **Optional Phase-2 Fork Layer (`scripts/pack-custom-r2.sh`, NOT in base R2):**
  - `--with-bluetooth`: patches `/etc/build.prop` via `patches/tb710fu/peripherals/bluetooth/{a2dp,le-profiles,le-offload}.patch` (re-enables AAC/aptX/aptX HD/LDAC priorities and defers LE Audio profile/offload flags to Lenovo vendor/system_ext).
  - `--with-offline-oobe`: patches `/etc/build.prop` via `patches/tb710fu/peripherals/product/oobe-offline.patch` (replaces `ro.setupwizard.require_network=any` with `ro.setupwizard.enable_bypass=true`).
  - `--with-landscape-boot`: patches `/etc/build.prop` via `patches/tb710fu/peripherals/product/landscape-boot.patch` (adds `ro.bootanim.set_orientation_logical_0=ORIENTATION_90` and `ro.setupwizard.rotation_locked=false`).
  - `--block-donor-ota`: adds `/etc/sysconfig/gb-tb710fu-block-donor-ota.xml` (`0644 0:0 u:object_r:system_file:s0`) disabling 9 GMS update components + 2 SetupWizard OTA components.

---

### 1.3 `system_ext` Partition (`system_ext.img.gz`)

- **Partition geometry:** `645,853,184` bytes (`615.93 MiB`), EROFS 4 KiB blocks, `build_time=1230768000`, EROFS payload `391,720,960` bytes (`95,635` blocks), 1,162 total inodes (`1,047` `mtime=1230768000`, `115` `mtime=0`).
- **Complete inventory of ALL customizations in `system_ext` (135 modified/added inodes across 6 functional groups):**

#### Group A: Retained Stock TB710FU ABI & HIDL Support (`mtime=1230768000`, imported via `gb-image::import` + `gb-firmware::runpath`)

| Image Path | Mode / Owner / SELinux | Size (B) | SHA-256 / Notes | Rebase Action (`301.R2+`) |
| --- | --- | ---: | --- | --- |
| `/apex/com.android.vndk.v34.apex` | `0644` `0:0` `system_file` | `24,981,504` | `c3578f3e3e7c225d1f475c177ce8cd035cea7194d15d830967aa8f329bdef2ab` (signed TB710FU stock VNDK v34 snapshot) | **Carry over byte-identical** from R2 / stock ROW |
| `/etc/vintf/manifest.xml` | `0644` `0:0` `system_file` | `2,230` | `90037a41...` — stock mica manifest + `<vendor-ndk><version>34</version></vendor-ndk>` via `gb-vintf::merge` | **Re-merge** `<vendor-ndk><version>34</version></vendor-ndk>` into `301.R2`'s `manifest.xml` |
| `/bin/hwservicemanager` | `0755` `0:2000` `hwservicemanager_exec` | `164,297` | `c1b99737...` — stock TB710FU binary, `patchelf` `RUNPATH=/system_ext/lib64/gb-hidl` | **Carry over byte-identical** from R2 |
| `/lib64/gb-hidl/` (dir, `mtime=0`) + 16 `.so` files (`mtime=1230768000`) | dir `0755 0:0`, files `0644 0:0` `system_lib_file` | `6,429,572` total | Private stock TB710FU libs for `hwservicemanager` (`android.hidl.token@1.0.so`, `libbase.so`, `libc++.so`, `libcrypto.so`, `libcutils.so`, `libhidl-gen-utils.so`, `libhidlbase.so`, `liblog.so`, `libpackagelistparser.so`, `libpcre2.so`, `libselinux.so`, `libtinyxml2.so`, `libutils.so`, `libvintf.so`, `libvndksupport.so`, `libz.so`), isolated with `RUNPATH=/system_ext/lib64/gb-hidl` | **Carry over byte-identical** from R2 (zero dependency on donor `/system/lib64`) |
| `/etc/init/hwservicemanager.rc` | `0644` `0:0` `system_file` (`mtime=0`) | `497` | `fec3f331...` — matches `patches/tb710fu/hwservicemanager.rc` | **Carry over** from repo |
| `/etc/init/gb-hidl-client-compat.rc` | `0644` `0:0` `system_file` (`mtime=0`) | `436` | `19e184e6...` — sets `hwservicemanager.always_sets_disabled false` at `early-init` (`patches/tb710fu/hidl-client-compat.rc`) | **Carry over** from repo |

#### Group B: Modified Donor Properties & SELinux Contexts/Policy (`mtime=1230768000`)

| Image Path | Exact Delta Applied on Top of Stock `mica` | Rebase Action (`301.R2+`) |
| --- | --- | --- |
| `/etc/build.prop` (`0600 0:0 system_file`) | Appends `\n# Preserve existing TB710FU diagnostic boot integration.\nro.debuggable=1\n` | **Optional (`--keep-debuggable`):** append to `301.R2` `etc/build.prop` for bring-up; omit for user/production |
| `/etc/selinux/system_ext_file_contexts` (`0644 0:0 file_contexts_file`) | (1) Removes exact line `/vendor/bin/hw/android\.hardware\.gatekeeper-service\.trusty u:object_r:hal_gatekeeper_desktop_exec:s0` (absent on TB710FU QTI vendor). (2) Appends 32 TB710FU label rules: `gb-boot-logger` (`gb_boot_logger_exec`), `/metadata/gb-port(/.*)?` (`gb_boot_logger_data_file`), `gb-virt-bin-irq-v1/*` (12 rules, legacy), `gb-virt-bin-memory-v1/*` (14 rules, legacy), `gb-terminal-mount` (`gb_terminal_mount_exec`), `/system_ext/gb-vendor-seccomp(/.*)?` (`vendor_configs_file`), `/dev/gunyah_share` (`vendor_gunyah_dev`), `gb-runtime-node-access` (`init_exec`), `gb-qesdsys` (`gb_qesdsys_exec`). *(Note: `gb-virt-bin-runtime-v1/*` gets its labels directly from EROFS `security.selinux` xattrs, matching `gb-virt-bin-irq-v1`!)* | **Re-apply** rule removal (if still present in `301.R2`) + append active TB710FU file context rules to `301.R2` `system_ext_file_contexts` (plus explicit `/system_ext/gb-virt-bin-runtime-v1/*` entries for cleanliness) |
| `/etc/selinux/system_ext_seapp_contexts` (`0644 0:0 seapp_contexts_file`) | Removes exact line `user=_app seinfo=platform name=com.qualcomm.telephony domain=radio_service type=app_data_file levelFrom=all` (invalid service-type domain; TB710FU has no telephony) | **Re-apply** conditional removal on `301.R2` if line still exists |
| `/etc/selinux/system_ext_service_contexts` (`0644 0:0 service_contexts_file`) | (1) Replaces `android.hardware.security.keymint.IRemotelyProvisionedComponent/strongbox` label with stock vendor label `u:object_r:hal_remotelyprovisionedcomponent_service:s0` (`context_patch::UseTargetLabel`). (2) Replaces `vendor.qti.qesdsys.IQesdSys/default` label `u:object_r:vendor_qesdk_service:s0` → `u:object_r:gb_qesdsys_service:s0` (`gb-framework::service_host`). | **Re-apply** both exact selector substitutions on `301.R2` `system_ext_service_contexts` |
| `/etc/selinux/system_ext_sepolicy.cil` (`0644 0:0 system_file`) | Appends **206 lines (L8076–L8281)** comprising 12 exact CIL fragments from `patches/`: (1) `diagnostics/gb-boot-logger.cil` (L8076–L8118), (2) `tb710fu/vm-runtime-kmsg.cil` (L8119–L8121), (3) `tb710fu/terminal-memory-policy.cil` (L8123–L8126), (4) `tb710fu/crosvm-memory-exec.cil` (L8128–L8129), (5) `tb710fu/crosvm-terminal-memory-exec.cil` (L8131–L8134), (6) `tb710fu/terminal-mount-worker.cil` (L8136–L8148), (7) `tb710fu/terminal-pty.cil` (L8150–L8164), (8) `tb710fu/vendor-seccomp-mount.cil` (L8166–L8168), (9) `tb710fu/runtime-bundle-reader.cil` (L8169–L8178), (10) `tb710fu/crosvm-required-pin-uring.cil` (L8180–L8188), (11) `tb710fu/terminal-compact-policy.cil` (L8190–L8199), (12) `tb710fu/qesdsys-host-v2.cil` (L8201–L8281). | **Re-append** selected CIL blocks onto `301.R2` `system_ext_sepolicy.cil` and validate via `secilc -N` against TB710FU `vendor` + `odm` |

#### Group C: All 15 Added Init `.rc` Files in `/etc/init/` (`0644 0:0 u:object_r:system_file:s0`, `mtime=0`)

| Init `.rc` Path | Size | Repo Source | Classification | Rebase Notes (`301.R2+`) |
| --- | ---: | --- | --- | --- |
| `/etc/init/hwservicemanager.rc` | 497 | `patches/tb710fu/hwservicemanager.rc` | **Essential** | Starts retained `hwservicemanager` for TB710FU HIDL HALs |
| `/etc/init/gb-hidl-client-compat.rc` | 436 | `patches/tb710fu/hidl-client-compat.rc` | **Essential** | `hwservicemanager.always_sets_disabled false` at `early-init` |
| `/etc/init/gb-tb710fu-gsc-capability.rc` | 539 | `patches/tb710fu/gsc-unavailable.rc` | **Essential** | Overrides `android.system.desktop.security.gscd` as `disabled` (no `/dev/tpm0`) |
| `/etc/init/gb-tb710fu-timberslide-capability.rc` | 543 | `patches/tb710fu/timberslide-unavailable.rc` | **Essential** | Overrides `timberslide` as `disabled` (no Chrome EC). **Check `301.R2` `timberslide.rc` cmdline matches!** |
| `/etc/init/gb-terminal-irq-early-mount.rc` | 2,547 | `patches/tb710fu/terminal-runtime-large-probe.rc` | **Essential** | At `post-fs-data`: runs `gb-runtime-node-access`, writes THP `shmem_enabled=advise` & `defrag=madvise`, runs `gb-terminal-mount enable-runtime`. Also defines opt-in `debug.gb.runtime_probe{,_large}`. |
| `/etc/init/gb-tb710fu-qesdsys-host.rc` | 1,042 | `patches/tb710fu/qesdsys-host-v2.rc` | **Essential (FIX PIN!)** | **BUG IN R2:** pins `ro.build.fingerprint=Dell/mica/mica:17/CL3B.260622.273.R1/16471258:user/release-keys`. Must template `301.R2+` `ro.product.build.fingerprint`! |
| `/etc/init/gb-tb710fu-vendor-seccomp-compat.rc` | 1,214 | `patches/tb710fu/vendor-seccomp-mount-v2.rc` | **Essential (FIX PIN!)** | **BUG IN R2:** pins stale `273.R1` fingerprint. Bind-mounts `qsap_qapeservice.policy` & `qesdksec.policy` (`+lseek: 1`) over `/vendor/etc/seccomp_policy/*`. Must template `301.R2+` fingerprint! |
| `/etc/init/gb-adb-boot-debug.rc` | 884 | `patches/tb710fu/adb-boot-debug.rc` | **Bring-up / Optional** | Enables authenticated USB ADB on `ro.debuggable=0` builds |
| `/etc/init/gb-boot-logger.rc` | 443 | `patches/diagnostics/gb-boot-logger.rc` | **Bring-up / Optional** | Starts `gb-boot-logger --service` at `early-init` → `/metadata/gb-port/second-stage.log` |
| `/etc/init/gb-vm-runtime-diagnostics.rc` | 658 | `patches/tb710fu/vm-runtime-diagnostics-v2.rc` | **Diagnostic / Optional** | Opt-in `debug.gb.vm_capture=1` / `debug.gb.vm_probe_protected=1` |
| `/etc/init/gb-terminal-memory-diagnostics.rc` | 1,526 | `patches/tb710fu/terminal-memory-diagnostics-v3.rc` | **Diagnostic / Optional** | Opt-in `debug.gb.vm_{shmem_policy,thp_defrag,compact}` |
| `/etc/init/gb-terminal-owner-diagnostics.rc` | 638 | `patches/tb710fu/terminal-owner-diagnostics.rc` | **Diagnostic / Optional** | Opt-in `debug.gb.terminal_prepare=1` (hardcodes `--user 11`) |
| `/etc/init/gb-terminal-mount.rc` | 812 | `patches/tb710fu/terminal-mount-worker.rc` | **Legacy** | Opt-in `debug.gb.terminal_mount=1/2` for legacy `gb-virt-bin-memory-v1` |
| `/etc/init/gb-crosvm-irq-override.rc` | 802 | `patches/tb710fu/crosvm-irq-override.rc` | **Legacy** | Opt-in `debug.gb.crosvm_irq_override=1/2` for legacy `gb-virt-bin-irq-v1` |
| `/etc/init/gb-crosvm-memory-override.rc` | 581 | `patches/tb710fu/crosvm-memory-override.rc` | **Legacy** | Opt-in `debug.gb.crosvm_memory_override=1/2` for legacy `gb-virt-bin-memory-v1` |

#### Group D: Active Terminal / AVF Gunyah + Venus Runtime (`mtime=0`)

| Image Path | Mode / Owner / SELinux / Caps | Size (B) | Origin & `301.R2+` Rebase Dependency |
| --- | --- | ---: | --- |
| `/bin/gb-terminal-mount` | `0755 0:0` `gb_terminal_mount_exec` | `665,216` | Static ARM64 Rust (`gb-boot-logger --example terminal_mount_worker`). **MUST RECOMPILE** with `301.R2` `com.android.virt` `FULL` (`crosvm`), `MINIMAL` (`crosvm_minimal`), and new `RUNTIME_INVENTORY` / `RUNTIME_INVENTORY_BYTES`. |
| `/bin/gb-runtime-node-access` | `0755 0:0` `init_exec` | `406,824` | Static ARM64 Rust (`gb-boot-logger --example runtime_node_access`). Runs as `u:r:ueventd:s0`, sets `/dev/gunyah_share` to `0:3013 0660`. **Donor-independent — carry over.** |
| `/bin/gb-boot-logger` | `0755 0:0` `gb_boot_logger_exec` | `709,376` | Static ARM64 Rust (`gb-boot-logger`). **Donor-independent — carry over** (if diagnostics enabled). |
| `/gb-virt-bin-runtime-v1/` (root dir) | `0755 0:2000` `system_file` | — | Bind-mounted over `/apex/com.android.virt/bin` at `post-fs-data`. |
| `/gb-virt-bin-runtime-v1/crosvm` | `0755 0:3013` `crosvm_exec` `cap_ipc_lock` (`0100000200008000...`) | `660,664` | Static ARM64 Rust (`crosvm_runtime_adapter.rs`). Translates `crosvm_debian` argv (`--mem`, `--gpu`, `--irqchip`, `--android-display-service`, `--force-disable-readonly-mem`, `--hypervisor=gunyah`, `--protected-vm-pseudo-unprotected`, `--hugepages`, `GB_AVF_DISPLAY_SERVICE=mica_v17`). **Verify CLI flags against `301.R2` `virtmgr`!** |
| `/gb-virt-bin-runtime-v1/crosvm_minimal` | `0755 0:3013` `crosvm_exec` `cap_ipc_lock` | `658,176` | Static ARM64 Rust adapter for `crosvm_minimal`. Routes unrelated VMs to `fallback/crosvm_minimal`. |
| `/gb-virt-bin-runtime-v1/runtime/bin/crosvm` | `0755 0:3013` `crosvm_exec` `cap_ipc_lock` | `13,083,480` | Custom Gunyah+Venus+ABI-v4-shim VMM (RUNPATH `$ORIGIN:/system_ext/lib64/gb-runtime-v1:$ORIGIN/../../lib64`). Carry over from R2 (or Phase-2 `--with-4g-vm`). **Check `301.R2` `/system/lib64` dynamic deps (`libaaudio`, `libcap`, `libbinder_ndk`, `libnativewindow`, `libbase`, `libcutils`, `libminijail`, `libprocessgroup`).** |
| `/gb-virt-bin-runtime-v1/runtime/bin/gb-host-image-probe` | `0755 0:3013` `crosvm_exec` | `37,184` | Host Vulkan/image diagnostic probe binary. Carry over from R2. |
| `/gb-virt-bin-runtime-v1/runtime/lib64/` (4 `.so`) | `0644 0:0` `system_lib_file` | `21,729,730` | `libgfxstream_backend.so` (5,704,536), `libvirglrenderer.so` (3,177,152), `libvncserver.so` (296,913), `libvulkan_freedreno.so` (12,551,129, Mesa Turnip `d4b6f1eb`, `RUNPATH=/system/lib64`). Carry over (or swap `libvirglrenderer.so` via `--with-virglrenderer`). |
| `/lib64/gb-runtime-v1/` (4 `.so` + `bundle.sha256`) | `0644 0:0` `system_lib_file` | `21,730,105` | Byte-identical mirror of `runtime/lib64/*` required because APEX linker namespace permits `/system_ext/lib64` (not `bin/runtime/lib64`). `bundle.sha256` auto-derived from main `bundle.sha256`. |
| `/gb-virt-bin-runtime-v1/runtime/licenses/` (6 files) | `0644 0:0` `system_file` | `27,289` | `ADDITIONAL-PERMISSIONS`, `LICENSE`, `LICENSE.GPL-2.0`, `LICENSING.md`, `Mesa-license.rst`, `Turnip-build.json`. Carry over. |
| `/gb-virt-bin-runtime-v1/fallback/{crosvm,crosvm_minimal}` + `gb-crosvm-real` | `0755 0:3013` `crosvm_exec` `cap_ipc_lock` | `20,302,616` | Fallback VMMs for non-Terminal VMs (e.g. Trusty/Microdroid). **Refresh `fallback/crosvm_minimal` from `301.R2` `com.android.virt.apex`; verify `gb-crosvm-real` IRQ-floor patch against `301.R2`!** |
| `/gb-virt-bin-runtime-v1/{crosvm_vu_fs,crosvm_vu_snd,early_virtmgr,fd_server,vfio_handler,virtmgr,virtualizationservice,vm,vmnic}` | Various `0:2000` / `0:3013`, `virtmgr` has `cap_ipc_lock`, `virtualizationservice` has `0100000201100001...` (`CAP_CHOWN`/`CAP_SETUID`/`CAP_NET_BIND_SERVICE`/etc.) | `11,932,744` | **9 sibling binaries copied verbatim from donor `com.android.virt.apex`!** **MUST BE REFRESHED from `301.R2`'s `com.google.android.virt.apex`** (preserving exact UID/GID/mode/SELinux/capabilities from the APEX payload!) so `virtualizationservice`/`virtmgr` match `301.R2` framework AIDL. |
| `/gb-virt-bin-runtime-v1/bundle.sha256` | `0644 0:0` `system_file` | `2,437` | Manifest of all 25 files in `/gb-virt-bin-runtime-v1/`. **Regenerate** after refreshing `301.R2` sibling binaries, then embed its new SHA-256 + byte length into `gb-terminal-mount`. |

#### Group E: Hardware Capability, Serviceability, QesdSys & Seccomp Shims

| Image Path | Mode / Owner / SELinux | Size (B) | Origin & `301.R2+` Rebase Action |
| --- | --- | ---: | --- |
| `/etc/permissions/gb-virtualization-framework.xml` | `0644 0:0` `system_file` (`mtime=0`) | `372` | Declares `<feature name="android.software.virtualization_framework" />` (`patches/tb710fu/virtualization-framework.xml`). **Carry over.** |
| `/etc/sysconfig/gb-tb710fu-repair-mode-boot-guard.xml` | `0644 0:0` `system_file` (`mtime=0`) | `737` | Disables `com.google.android.desktop.repairmode.receiver.BootCompletedReceiver` (`patches/tb710fu/repair-mode-boot-guard.xml`). **Carry over** (verify class still exists in `301.R2`). |
| `/etc/permissions/googlebook-port-serviceability-client.xml` | `0644 0:0` `system_file` (`mtime=1230768000`) | `308` | Registers `<library name="vendor.google.libraries.desktop.serviceability" file="/system_ext/framework/googlebook-port-serviceability-client.jar" />`. |
| `/framework/googlebook-port-serviceability-client.jar` | `0444 0:0` `system_file` (`mtime=1230768000`) | `49,616` | SHA-256 `847e1a7b...` — Tips constructor containment built by `crates/gb-framework/src/serviceability_client.rs`. **GATE:** compare `301.R2` stock `serviceability` JAR against `INPUT_SHA=5e4d4c63...`; if changed, rebuild via `PatchClient.java` against `301.R2` JAR (or skip if donor fixed Tips NPE/timeout). |
| `/etc/vintf/manifest/vendor.qti.qesdsys.service.xml` | `0644 0:0` `system_file` (`mtime=0`) | `298` | Declares `vendor.qti.qesdsys::IQesdSys/default` framework HAL. **Carry over.** |
| `/bin/gb-qesdsys` | `0755 0:0` `gb_qesdsys_exec` (`mtime=0`) | `784` | Shell launcher (`patches/tb710fu/qesdsys-launcher.sh`). **MUST UPDATE** trailing fingerprint argument from stale `273.R1` to `301.R2+` `ro.product.build.fingerprint`! |
| `/framework/gb-qesdsys-host.jar` | `0644 0:0` `system_file` (`mtime=0`) | `5,757` | `org.googlebook.port.qesdsys.QesdSysHost` (`gb-framework::service_host`). **Carry over** (verify against `301.R2` hidden-API/ServiceManager behavior). |
| `/gb-qesdsys/FrameworksUtilsSysService.apk` | `0644 0:0` `system_file` (`mtime=0`) | `82,334` | Unmodified TB710FU stock signed APK (`e7de3d38...`). **Carry over byte-identical.** |
| `/lib64/gb-qesdsys/libandroid_runtime.so` | `0644 0:0` `system_lib_file` (`mtime=0`) | `3,274,272` | Patched copy of donor `system/lib64/libandroid_runtime.so` (`dalvik.vm.usejit\0` → `dalvik.vm.gbjit\0\0`). **MUST RE-DERIVE from `301.R2`'s `/system/lib64/libandroid_runtime.so`!** |
| `/gb-vendor-seccomp/{qesdksec,qsap_qapeservice}.policy` | `0644 0:0` `vendor_configs_file` (`mtime=0`) | `1,551` + `1,542` | TB710FU vendor Minijail policies + `lseek: 1` (`gb-framework::seccomp_compat`). **Carry over byte-identical** (vendor unchanged). |

#### Group F: Superseded Legacy / Probe Artifacts in R2 `system_ext` (~172 MiB Raw — Safe to Drop by Default on `301.R2+`)

| Image Path | Count | Raw Bytes | Notes |
| --- | ---: | ---: | --- |
| `/gb-virt-bin-irq-v1/*` + `/etc/gb-crosvm-irq-LICENSE` | 12 | `29,731,636` | Superseded by `gb-virt-bin-runtime-v1`; only referenced by opt-in `gb-crosvm-irq-override.rc` |
| `/gb-virt-bin-memory-v1/*` + `/etc/gb-crosvm-memory-LICENSE` | 14 | `30,906,073` | Superseded by `gb-virt-bin-runtime-v1`; only referenced by opt-in `gb-crosvm-memory-override.rc` & `gb-terminal-mount.rc` |
| `/gb-virt-bin-terminal-v1/*` | 12 | `30,309,544` | Superseded by `gb-virt-bin-runtime-v1` |
| `/etc/gb-vm/terminal-normal-2g-v1/{guest-kernel.img,initrd.img}` | 2 | `81,592,706` | Historical 2 GiB probe guest kernel/initrd (`gb-framework/src/terminal_probe/ImmutableBootConfig.java`) |
| **Total reclaimable** | **40** | **`172,539,959` (~164.5 MiB)** | Dropping these on `301.R2+` (unless `--keep-legacy-virt-bundles` is passed) trims `system_ext` by ~100+ MiB compressed and avoids maintaining 36 stale APEX binaries. |

---

### 1.4 Hardware / Boot / AVB Partitions (`boot`, `init_boot`, `vendor_boot`, `vendor`, `vbmeta`, `vbmeta_system`)

| Partition | Base Origin in R2 | Exact Delta vs Stock TB710FU ROW (`059`) | Version Dependency on `276.R2` vs `301.R2+`? | Rebase Action (`301.R2+`) |
| --- | --- | --- | --- | --- |
| **`boot`** (96 MiB, Android boot v4) | TB710FU kernel `6.1.128-android14-11-g5c2cea985a84-ab13606743` | Custom kernel `Image` (35,428,864 B, SHA-256 `d3c70cb5...`: `CONFIG_UDMABUF=y`, Gunyah `gb-ram-pool` + `gunyah_share` patches) + header cmdline `gb_vm_pool_mib=2048` (or `4096` with `--with-4g-vm`). Chained at `vbmeta` rollback location 3 (`SHA256_RSA4096`). | **None.** Kernel ABI / KMI (`6.1.128-android14-11`) is tied to TB710FU `system_dlkm` + `vendor_dlkm`, not donor userspace. | **Keep byte-identical from R2** (or swap with `--with-4g-vm`). |
| **`init_boot`** (8 MiB, Android init_boot v4) | TB710FU stock `init_boot` (Android 14 / SDK 34 ramdisk, 22 CPIO entries, legacy LZ4) | `init` renamed to `init.gb-original` (2,714,376 B, `561c76e3...`) and replaced by static ARM64 `gb-boot-logger` PID 1 wrapper (613,488 B, `ea74b9a9...`) via `gb-boot::diagnostic`. | **None.** Wrapper forks logger (writing `/metadata/gb-port/first-stage.log`) and `execv("/init.gb-original")`. First-stage `init.gb-original` mounts `/system` via `vendor_boot` `fstab.qcom` and hands off to `/system/bin/init` from the new `301.R2` `system` partition. | **Keep byte-identical from R2** (useful for first `301.R2` boot capture; optional `--clean-init-boot` can restore stock uninstrumented `init_boot` once stable). |
| **`vendor_boot`** (96 MiB, Android vendor_boot v4) | TB710FU stock `vendor_boot` (311 ramdisk files, 304 `.ko` modules, 6 DTBs = 3,243,613 B, bootconfig 153 B) | `first_stage_ramdisk/fstab.qcom` patched via `gb-boot::build`: `system`, `system_ext`, `product` changed from `ext4` → `erofs ro`; `formattable` stripped from `/metadata` & `/data`. *(Optional Phase-2 `--with-row-dtb`: patches 6× `PRC\0` → `ROW\0` = 18 bytes in DTBs.)* | **None.** Only depends on `system`/`product`/`system_ext` being EROFS + `avb=vbmeta_system`. | **Keep from R2** (+ optional `--with-row-dtb`). |
| **`vendor`** (1,797.9 MiB, ext4) | TB710FU stock `vendor` (Android 14 / SDK 34, `ro.vndk.version=34`, `ro.board.api_level=34`, `plat_sepolicy_vers.txt=34.0`, `genfs_labels_version.txt` absent/0B, VINTF `target-level="8"`) | 3,332/3,334 regular files & 269/269 symlinks identical to stock ROW `059`. Only 2 files patched (`patches/tb710fu/remove-orphaned-debug-hooks.patch`): comments out `qti-testscripts` service/start in `/etc/init/hw/init.qcom.rc` (L741–746, L762) and `init.qti.ufs.debug.sh` exec in `/etc/init/hw/init.qti.ufs.rc` (L28–29). | **None directly.** Remains at Android 14 / `34.0` SELinux / VINTF level 8; compatibility burden lies on `301.R2+` `system`/`system_ext`/`product` retaining `34.0` SELinux mappings and FCM level 8. | **Keep byte-identical from R2.** |
| **`vbmeta`** (64 KiB, `SHA256_RSA4096`) | TB710FU root VBMeta template (rollback loc 0, flags 0) | Chains `recovery`@1, `vbmeta_system`@2 (RSA2048), `boot`@3 (RSA4096); authenticates `dtbo`, `init_boot`, `vendor_boot`, `odm`, `system_dlkm`, `vendor`, `vendor_dlkm`. | **None** as long as `vbmeta_system` uses the same AOSP RSA2048 key and hardware partitions don't change. | **Re-sign/verify** only if `vendor_boot` (`--with-row-dtb`) or `init_boot` changes; otherwise retain descriptors verbatim. |
| **`vbmeta_system`** (64 KiB, `SHA256_RSA2048`) | TB710FU system VBMeta template (rollback loc 0, flags 0) | Authenticates `pvmfw` (TB710FU preserved hash descriptor + `com.android.build.pvmfw.fingerprint`), plus `system`, `product`, `system_ext` hashtree descriptors and their `com.android.build.{system,product,system_ext}.{fingerprint,os_version,security_patch}` props. | **MUST REBUILD for `301.R2+`!** | **Rebuild** with new `301.R2+` hashtree descriptors & updated `com.android.build.*` props from `301.R2+` donor AVB footers/build.props, while **preserving `pvmfw` descriptor + `com.android.build.pvmfw.fingerprint`**. |

*(Preserved untouched on-device partitions not in the 9-image release set: `recovery_a`, `dtbo_a`, `odm_a`, `system_dlkm_a`, `vendor_dlkm_a`, `pvmfw_a`, `persist`, `modem`, `metadata`, and all slot B partitions.)*

---

## 2. Partition Size Headroom & `301.R2+` Compatibility Risk Assessment

### 2.1 Exact TB710FU `super` / Physical Capacity & AVB Headroom

Computed with pinned `third_party/avb/avbtool.py` (`--hash_algorithm sha256 --block_size 4096 --do_not_generate_fec --calc_max_image_size`):

| Partition | Total Slot-A Capacity (B / MiB) | Max AVB Payload (B / MiB) | R2 `276.R2` Payload (B / MiB) | R2 Utilization | Free Headroom (MiB) | R2 `.img.gz` Size vs 2.0 GB Cap |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `system` | `7,731,982,336` (7,373.79 MiB / 7.20 GiB) | `7,671,025,664` (7,315.66 MiB) | `1,112,113,152` (1,060.59 MiB) | `14.5%` | **6,255.07 MiB** | 944.7 MB / 2,000 MB |
| `product` | `3,248,455,680` (3,097.97 MiB / 3.03 GiB) | `3,222,802,432` (3,073.50 MiB) | `1,923,616,768` (1,834.50 MiB) | `59.7%` | **1,239.00 MiB** | **1,652.5 MB / 2,000 MB** ⚠️ |
| `system_ext` | `645,853,184` (615.93 MiB) | `640,692,224` (611.01 MiB) | `391,720,960` (373.57 MiB) | `61.1%` | **237.44 MiB** *(~340+ MiB w/o legacy)* | 310.2 MB / 2,000 MB |
| `vendor` | `1,885,253,632` (1,797.92 MiB) | `1,870,331,904` (1,783.69 MiB) | `1,855,418,368` (1,769.46 MiB) | `99.2%` | 14.22 MiB (unchanged) | 1,036.0 MB / 2,000 MB |
| `boot` | `100,663,296` (96.00 MiB) | `100,593,664` (95.93 MiB) | `35,434,496` (33.79 MiB) | `35.2%` | 62.14 MiB | 14.2 MB / 2,000 MB |
| `init_boot` | `8,388,608` (8.00 MiB) | `8,318,976` (7.93 MiB) | `2,424,832` (2.31 MiB) | `29.1%` | 5.62 MiB | 2.1 MB / 2,000 MB |
| `vendor_boot` | `100,663,296` (96.00 MiB) | `100,593,664` (95.93 MiB) | `11,939,840` (11.39 MiB) | `11.9%` | 84.55 MiB | 7.7 MB / 2,000 MB |

**Size risk takeaways:**
- TB710FU's fixed `super` LP layout (no GPT/LP resizing allowed by `gb-installer`) has generous raw EROFS headroom for `301.R2+` across all three userspace partitions — especially if `system_ext` drops the 40 superseded probe/legacy files (~164.5 MiB raw).
- **Watch `product.img.gz` vs the 2 GB packager cap:** `gb-build/src/rom_release.rs:193` and `scripts/pack-custom-r2.sh:996` reject any compressed `.img.gz >= 2,000,000,000` bytes. If `301.R2+` adds >347 MB of compressed APKs/AI assets to `product`, either `compresslevel=9` or split-archive support will be required even though the raw EROFS still fits comfortably inside `3,073.5 MiB`.

### 2.2 Technical Compatibility Risk Matrix (`276.R2` → `301.R2+`)

| Risk Area | Severity | Specific Failure Mode on `301.R2+` | Automated Preflight Gate in Rebase Pipeline |
| --- | --- | --- | --- |
| **`com.google.android.virt.apex` drift** | **CRITICAL** | `gb-terminal-mount` fails `verify_target(false)` because `301.R2` `crosvm`/`crosvm_minimal` SHA-256 or byte lengths changed; or stale `276.R2` `virtmgr`/`virtualizationservice` in `/gb-virt-bin-runtime-v1/` mismatch `301.R2` framework AIDL; or `301.R2` `virtmgr` passes new CLI flags rejected by `crosvm_runtime_adapter.rs` (which fails shut with exit 125). | Extract `301.R2` `com.google.android.virt.apex` inner payload, refresh all 9 sibling binaries + `fallback/crosvm_minimal`, regenerate `bundle.sha256`, recompile `gb-terminal-mount` with new `FULL`/`MINIMAL`/`RUNTIME_INVENTORY` pins, and inspect `301.R2` `virtmgr` CLI strings (`--android-display-service`, `--gpu`, `--irqchip`, `--force-disable-readonly-mem`). |
| **Hardcoded `273.R1` fingerprints & `gb-qesdsys` `libandroid_runtime.so`** | **CRITICAL** | `gb-tb710fu-qesdsys-host.rc`, `gb-tb710fu-vendor-seccomp-compat.rc`, and `/bin/gb-qesdsys` silently skip execution if fingerprint mismatches; reusing `276.R2` `libandroid_runtime.so` under `301.R2` ART crashes `app_process64` on JNI/runtime symbol drift. | Extract `ro.product.build.fingerprint` from `301.R2` `product/etc/build.prop` and template all 3 files; extract `301.R2` `system/lib64/libandroid_runtime.so` and assert unique match of `dalvik.vm.usejit\0` before patching to `dalvik.vm.gbjit\0\0`. |
| **SELinux `plat_sepolicy_vers` `34.0` & `secilc -N`** | **HIGH** | TB710FU vendor stays pinned at `34.0` (Android 14) with no `genfs_labels_version.txt` (defaults to `202404`). If `301.R2+` drops `mapping/34.0.cil`, renames a type referenced in our 12 CIL fragments (e.g., `vmlauncher_app`, `priv_app_all_virtmgr_crosvm`, `dexopt_chroot_setup`, `sysfs_transparent_hugepage`, `permissionmgr_service`), or introduces a conflicting `genfscon` on `/sys/vm/compact_memory`, early `init` fails to compile policy and kernel-panics into fastboot/EDL. | Verify presence of `{system,system_ext,product}/etc/selinux/mapping/34.0.cil` + `34.0.compat.cil` and run `secilc -N -m -M true -G -c 33` combining `301.R2` patched platform CIL + TB710FU `vendor` (`plat_pub_versioned.cil`, `vendor_sepolicy.cil`) + `odm` policy. Confirm `precompiled_sepolicy` hash mismatch forces clean runtime compile. |
| **EROFS superblock features vs Linux 6.1.128 kernel** | **HIGH** | `301.R2+` may enable newer EROFS incompat features (e.g., 48-bit addressing `0x80`, ZSTD/LZMA compression, `FRAGMENTS`/`DEDUPE`, or nonzero `mtime_nsec`). Linux 6.1.128 lacks newer EROFS features and `gb-image::assemble` refuses `feature_incompat & 0x80` or nonzero `mtime_nsec`. | Inspect `301.R2` EROFS superblocks (`feature_incompat`, `compr_algs`, block shift `12`, `mtime_nsec == 0`) BEFORE repacking; if `301.R2` switches compression/features, fall back to full `fsck.erofs --extract` + clean `mkfs.erofs -zlz4hc,level=9 -b4096` (compatible with 6.1.128) instead of `--incremental=data`. |
| **VINTF FCM level 8 & VNDK v34 deprecation** | **HIGH** | TB710FU `vendor` declares `target-level="8"` and `ro.vndk.version=34`. If `301.R2+` removes `compatibility_matrix.8.xml`, removes `<sepolicy-version>34.0</sepolicy-version>`, or breaks `apexd`/`linkerconfig` support for `com.android.vndk.v34.apex`, vendor HALs fail to start. | Assert `system/etc/vintf/compatibility_matrix.8.xml` exists, `compatibility_matrix.device.xml` contains `<sepolicy-version>34.0</sepolicy-version>`, `system_ext/etc/vintf/manifest.xml` retains `android.hidl.manager@1.2` + `android.hidl.token@1.0`, and `com.android.vndk.v34` does not collide with any donor APEX. |
| **SDK `37.1` / `serviceability-client` & `GooglebookPortMainUser` RRO** | **MEDIUM** | `301.R2+` may bump `sdk_full` (still Android 17 / SDK 37.x), modify `vendor.google.libraries.desktop.serviceability` JAR (breaking `gb-framework::serviceability_client`'s `INPUT_SHA`), or remove/rename `config_experimental_designateMainUser` in `framework-res.apk`. | Inspect `301.R2` `framework-res.apk` with `aapt2 dump resources` for `bool/config_experimental_designateMainUser` and rebuild RRO if `targetSdkVersion` changes; hash `301.R2` `serviceability` JAR and either reuse, re-patch via `PatchClient.java`, or disable with warning. |
| **`gb-framework::Recipe` hardcoded SHA-256 guards** | **MEDIUM** | `patches/mica-lenovo-tb710fu-context-integration.toml` pins exact `276.R2` `donor_source_sha256`, VINTF `donor_sha256`, and SELinux `donor_sha256`. Running existing `gb-cli` recipe commands unmodified will reject `301.R2+`. | Rebase script generates a fresh `301.R2`-pinned recipe/manifest dynamically from inspected donor hashes rather than reusing `276.R2` SHA-256 pins. |
| **Phase-2 unified diffs context drift** | **MEDIUM** | `pack-custom-r2.sh` applies `git apply` unified diffs against `276.R2` `/product/etc/build.prop` (which also pins exact SHA-256 `0688ac46...`), `/system/build.prop`, and `/system/etc/init/update_engine.rc`. Line numbers/context in `301.R2+` will differ. | Replace brittle line-context diffs in the rebase pipeline with semantic key-value property editors (verifying exact key presence/value before edit) and exact-stanza RC patching. |
| **Host `crosvm` / Turnip `/system/lib64` ABI** | **LOW-MED** | `runtime/bin/crosvm` links 12 donor `/system/lib64` libs (`libaaudio`, `libcap`, `liblog`, `libc++`, `libbinder_ndk`, `libnativewindow`, `libbase`, `libcutils`, `libminijail`, `libprocessgroup`, `libc`, `libm`, `libdl`); Turnip (`libvulkan_freedreno.so`) has `RUNPATH=/system/lib64`. | Automated `llvm-readelf` check verifying every `DT_NEEDED` of `runtime/bin/crosvm`, `libvirglrenderer.so`, `libgfxstream_backend.so`, `libvncserver.so`, and `libvulkan_freedreno.so` resolves against `301.R2` `/system/lib64` + `/system_ext/lib64/gb-runtime-v1`. |

---

## 3. Automated Rebase Script Architecture (`scripts/rebase-mica-donor.sh` Specification)

> **Design note:** This section specifies the exact architecture and file manifest for `scripts/rebase-mica-donor.sh` (to be implemented in a subsequent phase; NOT created yet). Like `scripts/pack-custom-r2.sh`, it is strictly offline, touches no device, uses tar-piped unprivileged Docker (`erofs-utils 1.8.6` + `secilc`), signs with pinned AOSP dev keys via `third_party/avb/avbtool.py`, canonicalizes through `gb-install template`, validates through `scripts/update-fork.sh manifest`, and publishes atomically (`RENAME_EXCL` / `RENAME_NOREPLACE`).

### 3.1 CLI Interface

```sh
./scripts/rebase-mica-donor.sh \
  --donor <MICA_301_RECOVERY_ZIP_OR_DIR> \
  --r2-base <ALPHA1_R2_DEVICE_DIR> \
  --out <NEW_OUTPUT_DIR> \
  [--plan] \
  [--profile minimal|full] \
  [--keep-debuggable] \
  [--keep-legacy-virt-bundles] \
  [--clean-init-boot] \
  [--with-peripherals] \
  [--with-bluetooth] \
  [--with-row-dtb] \
  [--with-landscape-boot] \
  [--with-offline-oobe] \
  [--block-donor-ota] \
  [--with-virglrenderer <LIBVIRGLRENDERER.SO>] \
  [--with-4g-vm <IMAGE> <CROSVM> <ADAPTER>] \
  [--root-key <TESTKEY_RSA4096.PEM>] \
  [--system-key <TESTKEY_RSA2048.PEM>] \
  [--version <INT>] \
  [--min-version <INT>]
```

- `--donor`: accepts either a raw `mica` recovery `.zip` (extracts `android-desktop_signed_recovery_image.bin` → GPT `system_a`, `product_a`, `system_ext_a`) or a directory containing pre-extracted `{system,product,system_ext}.img` (plus optional `vbmeta_system.img`).
- `--r2-base`: verified unmodified `alpha1-r2-device` release directory (provides TB710FU hardware partitions `boot`, `init_boot`, `vendor_boot`, `vendor`, `vbmeta`, `vbmeta_system` template with `pvmfw`, plus donor-independent TB710FU binary assets: `com.android.vndk.v34.apex`, `hwservicemanager`, `lib64/gb-hidl/*`, `gb-qesdsys/FrameworksUtilsSysService.apk`, `gb-qesdsys-host.jar`, `gb-vendor-seccomp/*`, `gb-runtime-node-access`, `gb-boot-logger`, `gb-virt-bin-runtime-v1/{crosvm,crosvm_minimal,runtime/*,fallback/crosvm,gb-crosvm-real}`).
- `--profile minimal` (default): omits the 40 legacy/probe files in Group F (`gb-virt-bin-{irq,memory,terminal}-v1`, `etc/gb-vm/*`, legacy override RCs), saving ~164.5 MiB raw in `system_ext`. `--profile full` retains diagnostic RCs (`gb-boot-logger.rc`, `gb-vm-runtime-diagnostics.rc`, `gb-terminal-memory-diagnostics.rc`, `gb-adb-boot-debug.rc`).

### 3.2 Nine-Stage Pipeline

| Stage | Name | Inputs | Operations & Fail-Fast Gates |
| --- | --- | --- | --- |
| **0** | **Verify & Extract Inputs** | `--donor`, `--r2-base`, keys | Verify `--r2-base` against pinned `R2_SUMS`, verify RSA4096/RSA2048 keys match `vbmeta`/`vbmeta_system`, extract donor `system_a`, `product_a`, `system_ext_a` EROFS payloads + donor AVB build properties (`com.android.build.{system,product,system_ext}.*`), extract R2 `vendor` + TB710FU carry-over assets into temp staging. |
| **1** | **Donor Compatibility Preflight** | Extracted `301.R2+` EROFS payloads + R2 `vendor` | **Hard gates (abort immediately on failure):** (a) EROFS superblock check (`block_size=4096`, `mtime_nsec==0`, kernel-6.1.128-compatible `feature_incompat` or select full repack mode); (b) raw payload size vs TB710FU `--calc_max_image_size` limits (`system` ≤ 7,315.66 MiB, `product` ≤ 3,073.50 MiB, `system_ext` ≤ 611.01 MiB); (c) `{system,system_ext,product}/etc/selinux/mapping/34.0.cil` present; (d) `system/etc/vintf/compatibility_matrix.8.xml` present & `compatibility_matrix.device.xml` lists `<sepolicy-version>34.0</sepolicy-version>`; (e) `system/bin/hwservicemanager` symlink exists; (f) `system/apex/com.google.android.virt.apex` readable and contains `bin/{crosvm,crosvm_minimal,...}`; (g) `system/lib64/libandroid_runtime.so` has exactly 1 occurrence of `dalvik.vm.usejit\0`; (h) `product` has no `com.android.vndk.v34` conflict; (i) `framework-res.apk` still defines `bool/config_experimental_designateMainUser`. |
| **2** | **Emit Rebase Plan & Dynamic Pins** | Stage 1 outputs | Read `301.R2+` `DONOR_FINGERPRINT` (`ro.product.build.fingerprint`), `DONOR_BUILD_ID`, `DONOR_INCREMENTAL`, `DONOR_SECURITY_PATCH`, `DONOR_SDK`, `DONOR_SDK_FULL`, and `com.android.virt` `FULL`/`MINIMAL` sizes + SHA-256s. Write `rebase-plan.json`. If `--plan` is set, print full compatibility report + headroom table and exit 0 without running Docker builds. |
| **3** | **Rebase `system` EROFS** | `301.R2` `system` payload + R2 `compatibility_matrix.device.xml` HAL block | Merge the 12 Lenovo/Dolby/C2 HAL groups + 3 vendor AIDL extensions into `301.R2` `/system/etc/vintf/compatibility_matrix.device.xml` (deduplicating canonical XML nodes, aborting if invalid XML). If `--with-peripherals`, render `17ef:6271` & `17ef:61a1` KLs from `301.R2` `Generic.kl` + add shared IDC. If `--block-donor-ota`, patch `update_engine.rc` stanza and `system/build.prop` `software_update_preference_visibility=false`. Rebuild EROFS (`mkfs.erofs --incremental=data` if 6.1.128-compatible superblock, else full clean `mkfs.erofs -zlz4hc,level=9 -b4096`) + verify `fsck.erofs` + full inode metadata/xattr/content hash verification. |
| **4** | **Rebase `product` EROFS** | `301.R2` `product` payload + `GooglebookPortMainUser.apk` | Stage `/overlay/GooglebookPortMainUser.apk` (rebuilt against `301.R2` `framework-res.apk` if SDK changed, else carried over from R2). Apply optional semantic property edits to `/etc/build.prop` (`--with-bluetooth`, `--with-offline-oobe`, `--with-landscape-boot`) and optional `/etc/sysconfig/gb-tb710fu-block-donor-ota.xml` (`--block-donor-ota`). Rebuild & verify EROFS. |
| **5** | **Rebase `system_ext` EROFS** | `301.R2` `system_ext` payload + `301.R2` `com.android.virt.apex` + `301.R2` `libandroid_runtime.so` + R2 carry-over assets + repo patches | Execute all 7 sub-steps: (5a) import `com.android.vndk.v34.apex` + merge `<vendor-ndk><version>34</version></vendor-ndk>` into `etc/vintf/manifest.xml`; (5b) import `bin/hwservicemanager` + `lib64/gb-hidl/*` (16 libs) + `hwservicemanager.rc` + `gb-hidl-client-compat.rc`; (5c) patch `system_ext_{file,seapp,service}_contexts` + append active CIL blocks to `system_ext_sepolicy.cil`; (5d) extract `301.R2` `libandroid_runtime.so`, patch `dalvik.vm.usejit\0` → `dalvik.vm.gbjit\0\0`, template `DONOR_FINGERPRINT` into `bin/gb-qesdsys`, `gb-tb710fu-qesdsys-host.rc`, and `gb-tb710fu-vendor-seccomp-compat.rc`, stage `gb-qesdsys/*`, `gb-vendor-seccomp/*`, `vendor.qti.qesdsys.service.xml`; (5e) extract `301.R2` `com.google.android.virt.apex` `apex_payload.img` → refresh 9 sibling binaries + `fallback/crosvm_minimal` in `gb-virt-bin-runtime-v1/` preserving exact xattrs & Linux capabilities, stage Gunyah `crosvm`/adapters/4 libs (applying `--with-virglrenderer` / `--with-4g-vm` if given), mirror 4 libs into `lib64/gb-runtime-v1/`, regenerate both `bundle.sha256` files, **compile `gb-terminal-mount` in a temp Cargo copy** with updated `FULL`, `MINIMAL`, `RUNTIME_INVENTORY`, `RUNTIME_INVENTORY_BYTES`; (5f) stage capability/guard XMLs, `gb-runtime-node-access`, `serviceability-client` (if matched/rebuilt), optional diagnostic RCs & `ro.debuggable=1`; (5g) rebuild & verify EROFS (`fsck.erofs`, xattrs, capabilities, ELF `DT_NEEDED` check against `301.R2` `/system/lib64`). |
| **6** | **Offline Cross-Partition Verification** | Rebased `{system,product,system_ext}` + R2 `vendor` | Run `secilc -N -m -M true -G -c 33` over `{system,system_ext,product}` CIL + `mapping/34.0{.cil,.compat.cil}` + TB710FU `vendor/{plat_pub_versioned,vendor_sepolicy}.cil` (must exit 0 and produce valid SELinux v33 binary policy!). Verify `gb-terminal-mount` binary contains new `FULL`, `MINIMAL`, and `RUNTIME_INVENTORY` digests. Verify all 3 EROFS payloads ≤ TB710FU `--calc_max_image_size`. |
| **7** | **Stage Hardware Partitions** | `--r2-base` | Copy `boot`, `init_boot`, `vendor_boot`, `vendor` raw payloads from `--r2-base`. Apply `--with-row-dtb` to `vendor_boot` if requested. Apply `--with-4g-vm` kernel `Image` + `gb_vm_pool_mib=4096` to `boot` if requested. |
| **8** | **AVB Signing & Chain Verification** | 7 leaf images + `vbmeta`/`vbmeta_system` templates + RSA keys | Add hashtree footers (4 KiB, sha256, no FEC, RSA2048) to `system`, `product`, `system_ext` with **`301.R2+` `com.android.build.{system,product,system_ext}.{fingerprint,os_version,security_patch}`** props; add hash/hashtree footers (RSA4096) to `boot`, `init_boot`, `vendor_boot`, `vendor` preserving TB710FU props/salts. Rebuild `vbmeta_system` (preserving TB710FU `pvmfw` hash descriptor & `com.android.build.pvmfw.fingerprint`) and `vbmeta` (preserving `recovery`@1, `dtbo`, `odm`, `system_dlkm`, `vendor_dlkm`, `vbmeta_system`@2, `boot`@3). Canonicalize `vbmeta`, `vbmeta_system`, `boot` via `gb-install template`. Run `avbtool verify_image` on all 9 images. |
| **9** | **Deterministic Release Packaging** | 9 verified `.img` files | Compress deterministically (`gzip -n`, `mtime=0`, level 6 — auto-retry level 9 or emit split warning if `product.img.gz >= 2,000,000,000` B), write `IMAGES_SHA256SUMS`, `manifest.json` (with `donor_build`, `donor_incremental`, `rebase_plan_sha256`, `runtime_verified: false`), `SHA256SUMS`, run `scripts/update-fork.sh manifest`, and atomically publish to `--out`. |

### 3.3 Declarative File Manifest Schema (`rebase-manifest.json`)

Every file touched by `scripts/rebase-mica-donor.sh` is declared in a single auditable manifest with explicit metadata and action class:

```json
{
  "schema_version": 1,
  "base_r2_release": "googlebookos-tb710fu-alpha1-r2-device-20261021",
  "donor_target": {
    "build_id": "<from 301.R2+>",
    "incremental": "<from 301.R2+>",
    "product_fingerprint": "<Dell/mica/mica:17/...>",
    "system_fingerprint": "<Android/desktop_system/desktop:17/...>",
    "security_patch": "<YYYY-MM-DD>",
    "sdk": 37,
    "sdk_full": "<37.x>"
  },
  "actions": [
    { "partition": "system", "path": "/system/etc/vintf/compatibility_matrix.device.xml", "op": "merge_vintf_hals", "required": true },
    { "partition": "system", "path": "/system/usr/keylayout/Vendor_17ef_Product_6271.kl", "op": "render_kl", "flag": "--with-peripherals" },
    { "partition": "system", "path": "/system/usr/keylayout/Vendor_17ef_Product_61a1.kl", "op": "render_kl", "flag": "--with-peripherals" },
    { "partition": "system", "path": "/system/usr/idc/Vendor_17ef_Product_6271.idc", "op": "copy_repo", "flag": "--with-peripherals" },
    { "partition": "system", "path": "/system/etc/init/update_engine.rc", "op": "patch_rc_disable", "flag": "--block-donor-ota" },
    { "partition": "system", "path": "/system/build.prop", "op": "set_prop", "flag": "--block-donor-ota" },

    { "partition": "product", "path": "/overlay/GooglebookPortMainUser.apk", "op": "carry_or_rebuild_rro", "mode": "0644", "uid": 0, "gid": 0, "selinux": "u:object_r:system_file:s0", "required": true },
    { "partition": "product", "path": "/etc/build.prop", "op": "set_props_semantic", "flag": "--with-bluetooth|--with-offline-oobe|--with-landscape-boot" },
    { "partition": "product", "path": "/etc/sysconfig/gb-tb710fu-block-donor-ota.xml", "op": "copy_repo", "flag": "--block-donor-ota" },

    { "partition": "system_ext", "path": "/apex/com.android.vndk.v34.apex", "op": "copy_from_r2", "required": true },
    { "partition": "system_ext", "path": "/etc/vintf/manifest.xml", "op": "merge_vintf_vndk34", "required": true },
    { "partition": "system_ext", "path": "/bin/hwservicemanager", "op": "copy_from_r2", "selinux": "u:object_r:hwservicemanager_exec:s0", "required": true },
    { "partition": "system_ext", "path": "/lib64/gb-hidl/*", "op": "copy_from_r2_dir", "count": 16, "selinux": "u:object_r:system_lib_file:s0", "required": true },
    { "partition": "system_ext", "path": "/etc/init/hwservicemanager.rc", "op": "copy_repo", "required": true },
    { "partition": "system_ext", "path": "/etc/init/gb-hidl-client-compat.rc", "op": "copy_repo", "required": true },
    { "partition": "system_ext", "path": "/etc/init/gb-tb710fu-gsc-capability.rc", "op": "copy_repo", "required": true },
    { "partition": "system_ext", "path": "/etc/init/gb-tb710fu-timberslide-capability.rc", "op": "copy_repo_verify_cmdline", "required": true },
    { "partition": "system_ext", "path": "/etc/init/gb-terminal-irq-early-mount.rc", "op": "copy_repo", "required": true },
    { "partition": "system_ext", "path": "/etc/init/gb-tb710fu-qesdsys-host.rc", "op": "template_fingerprint", "required": true },
    { "partition": "system_ext", "path": "/etc/init/gb-tb710fu-vendor-seccomp-compat.rc", "op": "template_fingerprint", "required": true },
    { "partition": "system_ext", "path": "/etc/permissions/gb-virtualization-framework.xml", "op": "copy_repo", "required": true },
    { "partition": "system_ext", "path": "/etc/sysconfig/gb-tb710fu-repair-mode-boot-guard.xml", "op": "copy_repo", "required": true },
    { "partition": "system_ext", "path": "/etc/vintf/manifest/vendor.qti.qesdsys.service.xml", "op": "copy_from_r2", "required": true },
    { "partition": "system_ext", "path": "/bin/gb-qesdsys", "op": "template_fingerprint", "mode": "0755", "selinux": "u:object_r:gb_qesdsys_exec:s0", "required": true },
    { "partition": "system_ext", "path": "/framework/gb-qesdsys-host.jar", "op": "copy_from_r2", "required": true },
    { "partition": "system_ext", "path": "/gb-qesdsys/FrameworksUtilsSysService.apk", "op": "copy_from_r2", "required": true },
    { "partition": "system_ext", "path": "/lib64/gb-qesdsys/libandroid_runtime.so", "op": "patch_donor_runtime_gbjit", "required": true },
    { "partition": "system_ext", "path": "/gb-vendor-seccomp/{qesdksec,qsap_qapeservice}.policy", "op": "copy_from_r2", "selinux": "u:object_r:vendor_configs_file:s0", "required": true },
    { "partition": "system_ext", "path": "/etc/permissions/googlebook-port-serviceability-client.xml", "op": "conditional_serviceability", "required": false },
    { "partition": "system_ext", "path": "/framework/googlebook-port-serviceability-client.jar", "op": "conditional_serviceability", "required": false },
    { "partition": "system_ext", "path": "/bin/gb-runtime-node-access", "op": "copy_from_r2", "mode": "0755", "selinux": "u:object_r:init_exec:s0", "required": true },
    { "partition": "system_ext", "path": "/gb-virt-bin-runtime-v1/*", "op": "compose_virt_bundle_from_donor_apex_and_r2", "required": true },
    { "partition": "system_ext", "path": "/lib64/gb-runtime-v1/*", "op": "mirror_runtime_libs", "required": true },
    { "partition": "system_ext", "path": "/bin/gb-terminal-mount", "op": "compile_rust_with_donor_pins", "mode": "0755", "selinux": "u:object_r:gb_terminal_mount_exec:s0", "required": true },
    { "partition": "system_ext", "path": "/etc/selinux/system_ext_{file,seapp,service}_contexts", "op": "patch_selinux_contexts", "required": true },
    { "partition": "system_ext", "path": "/etc/selinux/system_ext_sepolicy.cil", "op": "append_cil_fragments", "required": true },
    { "partition": "system_ext", "path": "/etc/build.prop", "op": "append_debuggable", "flag": "--keep-debuggable" },
    { "partition": "system_ext", "path": "/bin/gb-boot-logger", "op": "copy_from_r2", "flag": "--profile full" },
    { "partition": "system_ext", "path": "/etc/init/gb-{adb-boot-debug,boot-logger,vm-runtime-diagnostics,terminal-memory-diagnostics,terminal-owner-diagnostics}.rc", "op": "copy_repo", "flag": "--profile full" },
    { "partition": "system_ext", "path": "/gb-virt-bin-{irq,memory,terminal}-v1/* & /etc/gb-vm/*", "op": "drop_legacy", "flag": "--keep-legacy-virt-bundles" }
  ]
}
```

### 3.4 Post-Rebase Hardware Verification Checklist (First `301.R2+` Boot)

1. Confirm `init_boot` `/metadata/gb-port/first-stage.log` & `second-stage.log` show clean split-policy `secilc` compile and `SELinux: Enforcing`.
2. Confirm `getprop ro.build.fingerprint` matches `301.R2+` AND `vendor.qti.qesdsys.IQesdSys/default` + `/vendor/etc/seccomp_policy/{qesdksec,qsap_qapeservice}.policy` bind-mounts actually activated (verifying the R1 fingerprint bug fix!).
3. Confirm `hwservicemanager.ready=true` and TB710FU HIDL HALs (Bluetooth 1.1, Audio 7.1, Dolby DMS 2.0) register cleanly.
4. Confirm `/proc/self/mountinfo` shows `/gb-virt-bin-runtime-v1` bind-mounted on `/apex/com.android.virt/bin`, `/dev/gunyah_share` is `0660 root:3013`, and Terminal boots Debian with Venus/GLES + expected RAM policy (`2048` MiB or `4096` MiB).
5. Confirm HSUM main user creation (`GooglebookPortMainUser.apk`) and desktop login/setup complete cleanly.
