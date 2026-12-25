# Googlebook OS for Lenovo TB710FU (12 GB ROW fork)

Googlebook OS port for the Lenovo TB710FU (Qualcomm SM8650Q).
The donor is the Dell XPS Googlebook, codename `mica`.

[Upstream project website](https://gbos.bangprovn.com/)

The port brings over the Googlebook desktop and system stack while retaining
the tablet's vendor hardware support. The current build uses
`CL3B.260622.276.R2` userspace and a modified Linux 6.1 kernel from the
tablet's Android kernel tree.

This repository contains the Rust tools, device profile, kernel changes and
userspace patches. Firmware images, proprietary apps and libraries, signing
keys, and EDL programmers are not included.

## 12 GB ROW status

**The 12 GB tablet and native macOS USB flashing remain physically unqualified.**
This fork has a [12 GB profile](devices/lenovo-tb710fu-12gb.toml), host checks
and an installer ready for on-device testing. The installer discovers UFS
capacity and partition ranges from the tablet. It does not identify the RAM
variant. The [Alpha 1 installation guide](releases/alpha1/INSTALL.md) requires
the Android 16 `ZUI_17.5.04.059_260327_ROW` stock base and active slot A.

1. Before leaving stock ZUI, use [capture-stock-baseline.sh](scripts/capture-stock-baseline.sh)
   over authorized ADB. Keep a separate full stock backup and a tested recovery path.
2. After a successful boot, reconnect the same peripherals and run
   [verify-12gb-peripherals.sh](scripts/verify-12gb-peripherals.sh) with
   `--diff BASELINE_DIR`. Follow the [manual checks](docs/bringup-peripherals-plan.md)
   for the keyboard, touchpad, pen, Bluetooth audio, display and suspend.

The stock R2 backend still gives Terminal **2 GiB** even when the menu shows
4 GB. The [4 GiB kernel, crosvm and shim patches](patches/tb710fu/terminal/memory-policy.md)
are drafts. No 4 GiB guest boot has been verified on a tablet.

## Results from the 8 GB development tablet

Googlebook OS boots on the tablet with the desktop, Android setup and the
original Terminal app. Camera and microphone are working in the owner's R2
installation as well.

| Feature | Status |
| --- | --- |
| Desktop and tablet interaction | Working on TB710FU. |
| Touchscreen | Working for setup and desktop interaction. |
| Android setup | Owner confirms setup completes after a factory reset on R2. |
| Camera | Owner confirms it works; both cameras passed earlier frame-delivery tests. |
| Microphone | Owner confirms it works; earlier speaker/microphone pattern tests passed. |
| Built-in speakers | Playback passed earlier device tests. |
| Wi-Fi / Internet | Validated Wi-Fi and HTTPS worked in earlier device tests. |
| Sensors | Accelerometer, gyroscope, light, game rotation, gravity and linear acceleration delivered events. |
| USB / ADB | Authenticated ADB and development transfers work. |
| Terminal / Debian VM | Boots and runs commands with 2 GiB RAM on R2. |
| Terminal after reset | Firmware maps the app's fresh 4 GiB request to 2 GiB. The menu may still show 4 GB. |

When the original app requested 4 GiB, the adapter selected 2 GiB and a command
inside Debian confirmed the allocation.
Earlier hardware results have not all been repeated after the R2 factory reset.

## Known issues

- **Phone Link:** device discovery does not find the peer phone.
- **VM graphics:** GLES and limited Vulkan tests passed on earlier builds;
  broader native presentation, resizing and resume still need fixes.
- **Terminal lifecycle:** a rapid forced stop/restart can hit a resource-busy
  error until teardown finishes. Its memory menu can still display 4 GB.
- **User selection:** some EDL resets require selecting the existing main user.
- **Google services:** donor-specific Perks/serviceability is unsupported;
  Play certification is not established. See the
  [certification procedure](docs/play-certification.md) for the evidence
  capture, identity checks and the limits of Play Integrity on a re-signed build.
- **Updates:** there is no port OTA channel. Do not install donor hardware OTAs.

Bluetooth pairing/audio, external display, stylus and deep suspend/resume are
not fully tested. They are separate from the working features above.

See the [release notes](releases/alpha1/KNOWN_ISSUES.md) for testing limits.
Clean installation on a second tablet has not been tested.

## Build the tools

Use Rust stable (minimum 1.88). Apple Silicon Macs can build the CLI and
installer and run the portable checks. Use Linux x86_64 for the full firmware
build workflow.

On Apple Silicon, install Xcode Command Line Tools, Homebrew and Rust first.
Run [`./scripts/setup-macos-host.sh --check`](scripts/setup-macos-host.sh)
to inspect the host. Use `--setup` to install missing packages, set up the
pinned EDL client and Python environment, and fetch the public AVB test keys.
The script never contacts a tablet. See the [macOS guide](docs/dev-workflow-macos.md)
and [other bring-up notes](docs/).

Build both tools from the root of this fork's checkout.

```sh
cargo build --release --locked -p gb-cli -p gb-installer
target/release/gb --help
target/release/gb-install --help
```

Firmware processing also needs separately installed Android image tools.
Each image recipe specifies its tool paths, checksums and sandbox settings.
The project uses tools such as `avbtool`, `mkfs.erofs`, `fsck.erofs` and
`mkbootimg` rather than replacing them with custom filesystem writers.

## Install on TB710FU

The pinned [bkerler/edl](https://github.com/bkerler/edl) client requires
**Python 3.10+**. With the default Mac setup, pass
`--python ../edl-python/bin/python` on every EDL command. The bridge
auto-discovers Homebrew `libusb` on macOS. Its architecture must match Python's.

The [LTBox GUI route](releases/alpha1/LTBOX.md) also requires per-device
preparation. LTBox resets automatically before the separate verification
pass. This route has only been tested offline.

Use [install.sh](scripts/install/install.sh) on macOS or Linux and
[install.cmd](scripts/install/install.cmd) or [install.ps1](scripts/install/install.ps1)
on Windows.

Installation uses EDL/9008 only, with partition readback and device-side SHA-256
verification, following the method used for this port. It reads the connected
tablet's AVB images, uses that tablet's rollback values
separately for each chain location, and re-signs local copies before flashing.
Release templates must be personalized; do not flash them directly. A command
preview is the default, and writing requires an explicit option plus typed
confirmation. Unsupported device readback stops the process.

Read the [installation guide](releases/alpha1/INSTALL.md) for host dependencies,
keys, exact stock-base requirements and the current testing limits. The public
installer requires the matching stock programmer and an EDL-capable tablet that
accepts the configured signing chain. The development tablet boots with its
bootloader locked; other units remain unqualified. Protected rollback floors
cannot be inferred from an image header and are reported as unknown.

## Inspect firmware

Provide your own donor recovery image and stock tablet firmware. Inspection
reads the inputs without modifying them.

```sh
target/release/gb donor inspect mica-recovery.zip --out artifacts/mica.json
target/release/gb firmware inspect stock/ --out artifacts/stock.json

target/release/gb compat manifests \
  --donor artifacts/mica.json \
  --target artifacts/stock.json \
  --out artifacts/compatibility.json
```

The CLI supports ZIP, raw and Android sparse images, GPT and dynamic partition
metadata, boot images, and AVB metadata. Filesystem extraction uses configured
external tools. Unknown formats and missing requirements are reported explicitly.

Start with the [8 GB development profile](devices/lenovo-tb710fu.toml),
[12 GB ROW profile](devices/lenovo-tb710fu-12gb.toml),
[the generic device example](devices/example-tablet.toml), and
[the mica donor profile](donors/mica.toml). Input paths are placeholders;
firmware must be acquired separately. The donor profile pins the original R1
recovery input; the running port's R2 userspace was reconstructed from its
incremental OTA.

`gb port --help` lists the image assembly, signing and build commands. They need
recipes for the exact input firmware. The generic build pipeline does not yet
recreate the installed TB710FU ROM from a fresh checkout.

Exit code `0` means the operation completed, `1` means an error, and `2` means
processing completed with outstanding ROM requirements. Read the JSON report
before treating an output as a bootable image.

## Source layout

- `crates/`: firmware inspection, compatibility checks, build/cache orchestration,
  image assembly, AVB, VINTF, SELinux, and runtime test tools.
- `patches/tb710fu/`: kernel, Gunyah, crosvm, graphics and Android integration changes.
- `devices/` and `donors/`: typed profiles with observed facts kept separate from unknowns.
- `tests/`: host tests and small fixtures; no firmware dumps.
- `scripts/`: USB setup and diagnostic helpers.

The [kernel patch notes](patches/tb710fu/kernel/README.md) describe the Gunyah
changes and their source dependencies. Patches are tied to specific upstream
revisions; do not apply the series blindly to another kernel or tablet.

## Tests

```sh
./scripts/check.sh
```

Host tests cover parsers, manifests, compatibility rules, cache behavior and
patch contracts. Hardware tests require the tablet and external firmware inputs.
Some integration tests are ignored by default for that reason.
The installer also has signed-image tests with a simulated EDL backend.
Run the bridge tests with Python 3.10+ (on a Mac with the default setup,
substitute `../edl-python/bin/python` for `python3`).

```sh
cargo test --locked -p gb-installer -- --include-ignored
python3 -m unittest discover -s tests -p test_edl_installer_bridge.py
```

The signing tests invoke `python3` and `openssl` on PATH. Neither suite
accesses a physical USB device.

The main CLI's `gb flash plan` previews changes; it does not flash the tablet.
Keep a stock backup and a tested recovery path before attempting installation.
AVB signatures, rollback indices and partition sizes still apply.

## Credits and license

Thanks to [gbos-vm](https://github.com/skylartaylor/gbos-vm),
[Droid-VM](https://github.com/Droid-VM), and the Android, Linux, crosvm and Mesa
projects for the upstream work this port builds on.

Project code is licensed under [Apache 2.0](LICENSE), except the EDL installer
and Python bridge, which use [GPLv3](third_party/edl-bridge/LICENSE). They use
[B. Kerler's EDL client](https://github.com/bkerler/edl). Third-party code and
patches retain their own licenses, including GPL kernel components, BSD crosvm
code and MIT Mesa code. See the component notices alongside those files.
Googlebook OS and Lenovo firmware remain external dependencies.
