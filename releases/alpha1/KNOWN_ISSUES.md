# Alpha 1 working features and known issues

## 12 GB TB710FU ROW and host status

**The 12 GB tablet has not been physically qualified.** The
[12 GB profile](../../devices/lenovo-tb710fu-12gb.toml), host checks and
installer are ready for on-device testing. The installer reads the device's
own partition layout without assuming a RAM size. EDL access, signing-key
acceptance, boot and peripheral operation still need to be checked on that
unit. A clean installation on a second tablet remains untested.

Before leaving stock ZUI, [capture the baseline](../../scripts/capture-stock-baseline.sh).
After booting Googlebook OS, [compare the same peripherals](../../scripts/verify-12gb-peripherals.sh)
with `--diff BASELINE_DIR` and complete the [manual checks](../../docs/bringup-peripherals-plan.md).
Keep a separate full stock backup and tested recovery procedure.

The pinned `bkerler/edl` client requires **Python 3.10+**. On Apple Silicon,
[`./scripts/setup-macos-host.sh --check`](../../scripts/setup-macos-host.sh)
checks the host without contacting the tablet. The macOS bridge searches for
Homebrew `libusb` automatically. See [macOS setup](INSTALL.md#apple-silicon-macos)
for `--setup`, Python selection and library paths. Native macOS and Windows
USB flashing remain physically unqualified.

## Working on the 8 GB development tablet

- Googlebook desktop and normal tablet interaction.
- Android setup after factory reset: confirmed by the owner on R2.
- Camera and microphone: confirmed by the owner; earlier camera frame-delivery
  and known-pattern speaker/microphone tests also passed.
- Built-in speaker playback, Wi-Fi with validated HTTPS connectivity, and six
  exposed sensor streams passed earlier device tests. They have not all been
  repeated after the R2 factory reset.
- Authenticated USB ADB and development file transfers.
- Original Terminal / Debian VM with 2 GiB RAM. Guest command execution and the
  firmware's handling of a fresh 4 GiB default request were checked on R2.

## Bugs and incomplete features

- Phone Link does not discover the peer phone.
- VM graphics are partial. GLES and limited Vulkan workloads worked on earlier
  builds, but broader native presentation, resizing and resume are unfinished.
- The stock R2 backend gives Terminal **2 GiB** even if the menu shows 4 GB.
  The [4 GiB kernel, crosvm and shim patches](../../patches/tb710fu/terminal/memory-policy.md)
  are drafts. No 4 GiB guest boot has been verified on a tablet. Setting
  `gb_vm_pool_mib=4096` on R2 disables the pool.
- A rapid forced VM stop/restart can return a resource-busy error. Let teardown
  complete before reopening Terminal; do not repeatedly force-start VMs.
- After some EDL resets, the existing main Android user needs manual selection.
- Donor-specific Perks/serviceability features need GSC/TPM/EC functionality that
  is not implemented on the tablet. Google Play certification is not established;
  use the [certification procedure](../../docs/play-certification.md) to capture
  the device state before claiming a result.
- There is no port OTA channel. Official donor hardware OTAs are unsupported.

Bluetooth pairing/audio, external display, stylus, deep suspend/resume, charging
regulation and long mixed workloads still need end-to-end testing. A successful
BLE scan, sensor event or battery API call is not full qualification of a feature.

## Installation limits

The [EDL-only installer](INSTALL.md) requires the Android 16
`ZUI_17.5.04.059_260327_ROW` base, active slot A, the matching stock programmer
and an accepted signing chain. Offline tests cover per-device GPT/LP discovery,
AVB personalization, simulated writes and digest checks. Image-declared
indices do not establish protected rollback floors.
