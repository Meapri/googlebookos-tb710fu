# TB710FU Optional Touch, Input Latency & Touchpad Tuning Drafts

Evidence-backed, opt-in tuning drafts for TB710FU Googlebook OS Alpha 1 R2 (`CL3B.260622.276.R2`) derived from:
- Disassembly of `nt36532_ts.ko`, `lenovo_keyboard.ko`, `/vendor/bin/hw/vendor.lenovo.hardware.touchscreen-service`, and R2 `/system/lib64/libinputflinger.so`.
- Direct comparison against Stock ROW 059 (`TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327`).
- Live Phase-2 hardware telemetry (144 Hz active `3200x2000`, 44.34% SystemUI jank, 1,377 high input latency frames, 26,104 GPU missed frames, 60 Hz SF phase durations `11.33 ms + 5.33 ms`, `NVTCapacitiveTouchScreen` `GeometricScale: 0.100`, thermal SEVERE 46.7 °C).

Full Korean guide, exact before/after rationale, and **no-repack live ADB A/B test commands**: [`docs/opt-touch-tuning.md`](../../../../docs/opt-touch-tuning.md).

## Files

| File | Target Path in Image | Purpose | Apply Risk |
| --- | --- | --- | --- |
| `init-tb710fu-touch.rc` | `/system_ext/etc/init/gb-tb710fu-touch.rc` (or `/vendor/etc/init/`) | Sets 144 Hz SF phase durations + disables GL backpressure before SurfaceFlinger starts; sets `/proc/panel_direction = 3` (landscape 270°) and `/proc/report_threshold = 1` (highest tap sensitivity) on boot (auto-persisted across suspend/resume by `nvt_restore_cmd_func`). | Low (opt-in; reversible) |
| `vendor-sf-144hz.patch` | `/vendor/build.prop` (SHA-256 `8b9649df...`) | Direct `vendor/build.prop` alternative to the `debug.sf.*` `setprop` lines in `init-tb710fu-touch.rc`. | Low (requires vendor repack) |
| `system-blur-hwui.patch` | `/system/build.prop` (SHA-256 `6278498a...`) | Restores Stock 059 GPU-saving `ro.surface_flinger.supports_background_blur=0`, `ro.launcher.blur.appLaunch=0`, and 3200×2000 HWUI cache sizes; non-overlapping with `hide-software-update-pref.patch`. | Low |
| `idc/NVTCapacitiveTouchScreen.idc` | `/system/usr/idc/NVTCapacitiveTouchScreen.idc` | Explicit touchscreen IDC fixing `GeometricScale: 0.100` 10× under-scaling of `ABS_MT_TOUCH_MAJOR` (`0..255`) via `touch.size.calibration = diameter` + `touch.size.scale = 1.0`. Verify raw `ABS_MT_TOUCH_MAJOR` via `getevent -lt` first. | Opt-in / A/B test |
| `idc/Lenovo_Keyboard_Pack_For_Yoga_Tab_Touchpad.idc` | `/system/usr/idc/Lenovo_Keyboard_Pack_For_Yoga_Tab_Touchpad.idc` | Touchpad-only `libgestures` wiggle/lift-jitter filter IDC. **Only loaded when shared `Vendor_17ef_Product_6271.idc` is NOT installed** (VID/PID lookup overrides device-name lookup). | Opt-in / A/B test |
| `validate.py` | Offline verifier | Validates `.rc` proc paths/ranges, `.idc` key syntax against R2 `libinputflinger.so`, and `.patch` applicability (`--r2-root` optional). | Read-only check |

## Offline Validation

```sh
python3 patches/tb710fu/opt/touch/validate.py
# With an extracted R2 tree containing vendor/build.prop and system/build.prop:
python3 patches/tb710fu/opt/touch/validate.py --r2-root /path/to/extracted-r2
```
