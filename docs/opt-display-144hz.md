# TB710FU 144Hz 디스플레이·SurfaceFlinger·VSync·자동회전 최적화 분석

대상 이미지:
- **R2**: `googlebookos-tb710fu-alpha1-r2-device-20261021` (`CL3B.260622.276.R2`, Android 17 / SDK 37)
- **순정 ROW 059**: `TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327` (Android 16 / SDK 36)
- **패치 위치**: [patches/tb710fu/opt/display/](../patches/tb710fu/opt/display/README.md)

---

## 1. 핵심 요약 (이미지·바이너리 + 실기기 대조 결과)

| 영역 | 실기기 관측 증상 | R2 바이너리/설정에서 확인한 근본 원인 | 조치 |
| --- | --- | --- | --- |
| **자동회전 불능** | `accelerometer_rotation=1`, `user_rotation=1`, 가속도계 정상이나 회전 안 됨 (`mFixedToUserRotation=true`, listener 비활성) | `/system/etc/permissions/features.xml`의 `android.hardware.type.pc` → `WindowManagerService.mIsPc=true` → `DisplayRotation.configure()`가 `config.override_forced_orient!=true`일 때 `mDefaultFixedToUserRotation=true` 강제 | [01-auto-rotation-enable.patch](../patches/tb710fu/opt/display/01-auto-rotation-enable.patch) (`config.override_forced_orient=true`) + 선택 RRO([rro-tablet-rotation/](../patches/tb710fu/opt/display/rro-tablet-rotation/)) |
| **144Hz 대규모 GPU 프레임 드롭** | 144.00Hz(3200×2000) 동작 중 SF `Total missed 26,616` / **`GPU missed 26,104` (98.1%)**, SystemUI `44.34%` jank(중앙값 13ms, P95 34ms), Launcher `31.44%`, Desktop Tips `60.07%` | ① `/vendor/build.prop:384-390`의 **60Hz 고정 duration**(`app=11.33ms`, `sf=5.33ms`, `earlyGl.sf` 여유 없음) ② `/vendor/build.prop:365-366`: A17 SF에서 `debug.sf.latch_unsignaled`가 **삭제**되었는데 `debug.sf.auto_latch_unsignaled=0`이 A17 기본값(`1`)을 강제 비활성화 ③ `predict_hwc_composition_strategy=0` ④ `enable_gl_backpressure=1` ⑤ `/system/build.prop:133` `set_idle_timer_ms=1000` (ROW `2000`) | [gb-display-144hz.rc](../patches/tb710fu/opt/display/gb-display-144hz.rc) (Stage 1) + [02-sf-idle-timer-row.patch](../patches/tb710fu/opt/display/02-sf-idle-timer-row.patch) + 선택 [gb-display-144hz-nobackpressure.rc](../patches/tb710fu/opt/display/gb-display-144hz-nobackpressure.rc) (Stage 2) |
| **주사율 보팅(60Hz 제한 여부)** | `144.00 Hz`, `default_peak=240`, `touch_timer=2000ms`, `idle_timer=1000ms` | Googlebook OS가 60Hz로 강제 제한하지 않음. `/vendor/overlay/FrameworksResTarget_Vendor.apk` (`priority=500`)가 `config_defaultPeakRefreshRate=240`, `config_defaultRefreshRate=144`를 유지하며 `display_id_4630947039571902851.xml`에도 밝기 구간 주사율 제한 없음 | Idle 타이머만 ROW 기준(`2000ms` + `imminent=1000ms`)으로 완화 |
| **초기 부팅·잠금화면 방향** | `user_rotation=1` (가로 90°), 터치/펜 축 정상 | `/vendor/etc/init/hw/init.target.rc:122`의 `primary_display_orientation=ORIENTATION_270` 보존 + `ro.bootanim.set_orientation_logical_0=ORIENTATION_90` / `ro.setupwizard.rotation_locked=false` (`libbootanimation_preapex.so` 및 `DisplayRotation.readDefaultDisplayRotation()` 검증 완료) | 기존 `landscape-boot.patch` 유지 ([03-early-boot-landscape.patch](../patches/tb710fu/opt/display/03-early-boot-landscape.patch) 동일). 잠금화면·180° 회전은 선택 RRO로 복원 |

---

## 2. 정밀 분석 근거

### 2.1 주사율 보팅 · DisplayConfig · 컬러/HDR

1. **`/vendor/etc/displayconfig/display_id_4630947039571902851.xml`** (SHA-256 `d25a2f52...`, ROW와 바이트 일치):
   - 52개 포인트의 `screenBrightnessMap` (`0.2289`–`782.4283` nits), `highBrightnessMode` (`enabled="true"`, `transitionPoint=0.85`, `minimumLux=10000`, `sdrHdrRatioMap` 8.0→1.5), 밝기 램프 속도(`0.06/0.04`, `3000ms`)만 정의하며 `<refreshRate>` 제한 구간이 없다.
2. **프레임워크·오버레이 주사율 리소스 (`aapt2 dump resources`)**:
   - R2 `framework-res.apk`: `config_defaultPeakRefreshRate=0`, `config_defaultRefreshRate=60`, `config_supportsSeamlessRefreshRateSwitching=true`, 밝기/조도 존 배열 모두 빈 배열 `[]`.
   - R2 `/product/overlay/FrameworksResCommon_Sys.apk` (`priority=100`): `defaultPeak=240`, `defaultRefresh=0`.
   - R2 `/product/overlay/FrameworkDesktopOverlay.apk` (`priority=200`): `defaultPeak=1000`, `defaultRefresh=0`, `config_cameraRefreshRateRangeEnabled=false`, `config_appExternalDisplayBaseModeRefreshRateVoteEnabled=false`.
   - R2 `/vendor/overlay/FrameworksResTarget_Vendor.apk` (`priority=500`): **`config_defaultPeakRefreshRate=240`, `config_defaultRefreshRate=144`** (실기기 `default_peak=240`, 144Hz 부팅과 정확히 일치).
3. **Idle / Touch 타이머 차이**:
   - `/vendor/build.prop:168-169`: `ro.surface_flinger.use_content_detection_for_refresh_rate=true`, `ro.surface_flinger.set_touch_timer_ms=2000`.
   - R2 `/system/build.prop:133`: `ro.surface_flinger.set_idle_timer_ms=1000` (순정 ROW `/system/build.prop:284-285`는 `set_idle_timer_ms=2000`, `display_update_imminent_timeout_ms=1000`). R2 `/system/bin/surfaceflinger`에서 `display_update_imminent_timeout_ms` 문자열(`0x161dc`)과 `plat_property_contexts` 정의를 모두 확인했다.
4. **HDR / WCG / HWUI / Blur**:
   - `/vendor/build.prop:104,163-167,171`: `ro.hwui.use_vulkan=true`, `has_wide_color_display=true`, `has_HDR_display=true`, `use_color_management=true`, `wcg_composition_dataspace=143261696`(Display-P3), `max_frame_buffer_acquired_buffers=3`.
   - `/product/etc/build.prop:195-196`: `persist.sys.display.enable_hdr_mode_splitting=true`, `persist.sys.settings.hide_hdr_brightness_slider=true`.
   - `FrameworkDesktopOverlay.apk`: `config_availableColorModes=[0, 256]`, `config_mappedColorModes=[0, 256, 0, 0]`, `config_setColorTransformAccelerated=true`, `config_displayColorFadeDisabled=true`.
   - R2 `/system/bin/surfaceflinger`(`0x2c960c–0x2c9638`)에서 `ro.surface_flinger.supports_background_blur` 기본값은 이미 `'0'`이며, R2 `/system/lib64/libhwui.so`에서는 ROW에 있던 레거시 `ro.hwui.*_cache_size` 속성들이 제거되었음을 확인했다(불필요한 dead prop 추가 안 함).

---

### 2.2 144Hz SurfaceFlinger 26,104 GPU Missed Frames 근본 원인

R2 `/system/bin/surfaceflinger` (AArch64 ELF, 9.1 MiB)의 `WorkDuration::constructOffsets` (`0x2bfb60`) 및 생성자(`0x2bfc60`), `enable_gl_backpressure` (`0x2c95c8`), `auto_latch_unsignaled` (`0x2cc5d0`), `predict_hwc_composition_strategy` (`0x2c9694`)를 직접 역어셈블해 확인한 결과다.

1. **60Hz 기준 하드코딩 Duration (`/vendor/build.prop:384-390`)**:
   - `debug.sf.use_phase_offsets_as_durations=1`
   - `late/early/earlyGl.app.duration = 11333333` (11.333 ms)
   - `late/early/earlyGl.sf.duration  = 5333333` (5.333 ms)
   - 합계 `16.666 ms = 1/60s`로 60Hz 단일 프레임 예산이며, `earlyGl`(GPU 클라이언트 합성)과 `late`(HWC 합성)가 동일하다.
   - 144Hz(`T = 6.944 ms`)에서는:
     - `app=11.333 ms`가 `1.63T`, 합계 `16.666 ms = 2.40T` 파이프라인이 된다.
     - 3200×2000 (6.4 MP) 데스크톱 창·그림자·라운딩으로 `RenderEngine` GPU 합성이 개입할 때 `earlyGl.sf.duration`이 고작 **`5.333 ms`**밖에 주어지지 않아 데드라인 초과(`GPU missed`)가 연쇄 발생한다.
   - 참고: `/vendor/build.prop:380`의 `debug.sf.enable_advanced_sf_phase_offset=1`은 R2 Android 17 `surfaceflinger` 바이너리에 존재하지 않는 레거시 속성이다.

2. **Android 17에서 `debug.sf.latch_unsignaled` 제거 + `auto_latch_unsignaled=0` 충돌 (`/vendor/build.prop:365-366`)**:
   - `/vendor/build.prop`는 구형 QTI 방식대로 `debug.sf.latch_unsignaled=1` + `debug.sf.auto_latch_unsignaled=0`을 설정한다.
   - 그러나 R2 `/system/bin/surfaceflinger`에는 **`debug.sf.latch_unsignaled` 문자열 자체가 존재하지 않으며**, 오직 `debug.sf.auto_latch_unsignaled`만 남았다(A17 기본값 `1`, `0x2cc5dc: mov w1, #0x1`).
   - 결과적으로 `/vendor/build.prop:366`이 **모든 unsignaled buffer latching을 전면 차단**한다. SF가 VSync `-5.333 ms` 시점에 깨어났을 때 앱 GPU 펜스가 조금만 늦어도 래치를 거부하고 144Hz 한 주기(`6.944 ms`)를 통째로 스킵한다 → 실효 프레임 간격이 `2 × 6.944 = 13.89 ms`로 떨어지며, 이것이 실측 **SystemUI 중앙값 13 ms / 44.34% jank**와 정확히 부합한다.

3. **HWC 전략 예측 비활성화 + GPU Backpressure 연쇄 스톨 (`/vendor/build.prop:379,398`)**:
   - `debug.sf.predict_hwc_composition_strategy=0`이 A17 기본값(`1`, `0x2c96a4`)을 꺼서 GPU 합성 전환 시 `earlyGl` 사전 스케줄링을 막는다.
   - `debug.sf.enable_gl_backpressure=1` (`0x2c95d4`, 기본 `1`)은 이전 GPU 합성 펜스가 미완료일 때 다음 프레임을 강제 스킵(`kBackpressureGpuComposition`)한다.

4. **왜 `/system/build.prop`이 아닌 `/system_ext/etc/init/gb-display-144hz.rc`인가?**:
   - `pack-custom-r2.sh`는 `vendor.img`를 무수정 보존한다.
   - 비-`ro.` 속성(`debug.sf.*`)은 `init`이 `/vendor/build.prop`을 `/system`·`/product` 뒤에 적재하며 덮어쓰므로 `build.prop` 패치로는 재정의할 수 없다.
   - R2 `/system/etc/init/hw/init.rc` 부팅 순서는 `post-fs-data` → **`early-boot` (548행)** → `boot` (1119행, `class_start core`로 `surfaceflinger` 기동)이다. 따라서 `/system_ext/etc/init/gb-display-144hz.rc`의 `on early-boot` 블록은 모든 `build.prop` 적재 직후, `surfaceflinger` 시작 직전에 안전하게 `debug.sf.*`를 덮어쓴다.

5. **`WorkDuration::constructOffsets` (`0x2bfb60`) 시뮬레이션 비교**:
   - `app.duration = -1`을 주면 AOSP `WorkDuration`이 각 주사율에 맞춰 자동으로 `app = vsyncDuration` (`1.00T`)을 계산한다.
   - Stage 1 설정(`late.sf=4.5ms`, `early.sf=6.5ms`, `earlyGl.sf=9.5ms`, `app=-1`):

| 주사율 (`T`) | 모드 | 기존 R2 (`sf / app / 합계`) | Stage 1 (`sf / app / 합계`) | 개선 효과 |
| --- | --- | --- | --- | --- |
| **144 Hz** (`6.94 ms`) | `late` (HWC) | `5.33 / 11.33 / 16.67 ms (2.40T)` | `4.50 / 6.94 / 11.44 ms (1.65T)` | 파이프라인 지연 **-5.23 ms** |
| **144 Hz** (`6.94 ms`) | `early` | `5.33 / 11.33 / 16.67 ms (2.40T)` | `6.50 / 6.94 / 13.44 ms (1.94T)` | 2프레임 이내 유지 |
| **144 Hz** (`6.94 ms`) | `earlyGl` (GPU) | `5.33 / 11.33 / 16.67 ms (2.40T)` | `9.50 / 6.94 / 16.44 ms (2.37T)` | GPU 합성 예산 **+78%** (`+4.17 ms`) |
| **120 Hz** (`8.33 ms`) | `late` / `earlyGl` | `16.67 ms (2.00T)` | `12.83 ms (1.54T)` / `17.83 ms (2.14T)` | 균형 스케일링 |
| **60 Hz** (`16.67 ms`) | `late` / `earlyGl` | `16.67 ms (1.00T)` | `21.17 ms (1.27T)` / `26.17 ms (1.57T)` | 60Hz 앱 예산 `16.67 ms` 보존 |

---

### 2.3 자동회전 차단 (`mFixedToUserRotation=true`) 및 초기 방향

1. **자동회전 차단 근본 원인 (`services.jar!classes3.dex` 역컴파일 확인)**:
   - `/system/etc/permissions/features.xml:75`가 `<feature name="android.hardware.type.pc" />`를 선언 → `WindowManagerService.mIsPc = true`.
   - `DisplayRotation.configure(int, int)` (`[53b1dc]`, 오프셋 `0077–00b5`):
     ```java
     mDefaultFixedToUserRotation =
         (isCar || isTv || mService.mIsPc || mDisplayContent.shouldRotateWithContent())
         && !"true".equals(SystemProperties.get("config.override_forced_orient"));
     ```
   - `mDefaultFixedToUserRotation == true`이면 `isFixedToUserRotation()`이 `true`를 반환하고:
     - `needSensorRunning()` (`0000–0007`)이 즉시 `false`를 반환 → `WindowOrientationListener` 미등록.
     - `rotationForOrientation()` (`0061–0069`)이 `accelerometer_rotation=1`을 무시하고 항상 `mUserRotation` 반환.
   - **해결**: `android.hardware.type.pc`는 데스크톱 모드·프리폼·Play 스토어 기능에 필수이므로 절대 제거하지 않고, `/system/build.prop`에 **`config.override_forced_orient=true`**만 추가한다 (`plat_property_contexts`: `config.` → `u:object_r:config_prop:s0`, `system_server` 읽기 허용 확인 완료).
2. **180° 역방향 가로 및 잠금화면 회전 (ROW vs R2 `framework-res.apk`)**:
   - ROW 059: `config_allowAllRotations=true`, `config_enableLockScreenRotation=true`.
   - R2: `config_allowAllRotations=false`, `config_enableLockScreenRotation=false` (`FrameworkDesktopOverlay.apk`도 미정의).
   - `DisplayRotation.rotationForOrientation` (`0173–0184`)은 `config_allowAllRotations=false`일 때 180° 센서 회전을 무시한다. 필요 시 [rro-tablet-rotation/](../patches/tb710fu/opt/display/rro-tablet-rotation/)로 `/product/overlay/Tb710fuRotationOverlay.apk` (`priority=990`, `isStatic=true`, 기존 `GooglebookPortMainUser.apk` 패턴 준수)를 빌드해 복원한다.
3. **초기 부팅 방향과 터치/펜 축 보존**:
   - `/vendor/etc/init/hw/init.target.rc:122-123`의 `ro.surface_flinger.primary_display_orientation=ORIENTATION_270` 및 `debug.sf.ignore_hwc_physical_display_orientation=true`는 그대로 유지해야 `NVTCapacitiveTouchScreen` / `NVTCapacitivePen` (`ABS_X 0–20000`, `ABS_Y 0–32000`) 좌표축이 틀어지지 않는다.
   - `ro.bootanim.set_orientation_logical_0=ORIENTATION_90`은 R2 `libbootanimation_preapex.so` (`parseOrientationProperty`)와 `services.jar` (`DisplayRotation.readDefaultDisplayRotation`, `[53a8e4]` 오프셋 `0039–0057`) 양쪽이 모두 읽으므로, 부트애니메이션과 초기 SystemUI/잠금화면/SUW를 가로(90°)로 시작한다.

---

## 3. 패치 Diff 요약

### 3.1 `01-auto-rotation-enable.patch` (`/system/build.prop`)
```diff
--- a/system/build.prop
+++ b/system/build.prop
@@ -164,6 +164,9 @@
 ro.khungtask.enable=true
 apexd.config.erofs_file_backed_mount.use_dio=true
 persist.sys.sf.color_saturation=1.0
+# TB710FU tablet: android.hardware.type.pc sets DisplayRotation.mDefaultFixedToUserRotation=true;
+# override forced user-rotation lock so accelerometer auto-rotation works while keeping Desktop Mode.
+config.override_forced_orient=true
 bluetooth.hfp.software_datapath.enabled=false
 bluetooth.hfp.swb.supported=false
 bluetooth.sco.managed_by_audio=false
```

### 3.2 `02-sf-idle-timer-row.patch` (`/system/build.prop`)
```diff
--- a/system/build.prop
+++ b/system/build.prop
@@ -130,7 +130,9 @@
 fw.user.log_non_compliance=1
 fw.user.log_hsu_notification_title=true
 persist.sys.settings.enable_desktop_ui=true
-ro.surface_flinger.set_idle_timer_ms=1000
+# TB710FU 144Hz: align idle/imminent timers with stock ROW 059 (/system/build.prop:284-285).
+ro.surface_flinger.set_idle_timer_ms=2000
+ro.surface_flinger.display_update_imminent_timeout_ms=1000
 software_update_preference_visibility=true
 persist.messages.tablet.remote_mode.enabled=true
 persist.messages.tablet.only_show_remote_mode_screen.enabled=true
```

### 3.3 `gb-display-144hz.rc` (`/system_ext/etc/init/gb-display-144hz.rc`)
```rc
on early-boot
    setprop debug.sf.use_phase_offsets_as_durations 1
    setprop debug.sf.late.sf.duration 4500000
    setprop debug.sf.early.sf.duration 6500000
    setprop debug.sf.earlyGl.sf.duration 9500000
    setprop debug.sf.late.app.duration -1
    setprop debug.sf.early.app.duration -1
    setprop debug.sf.earlyGl.app.duration -1
    setprop debug.sf.auto_latch_unsignaled 1
    setprop debug.sf.predict_hwc_composition_strategy 1
```

---

## 4. ADB 검증 절차

### 4.1 리플래시 전 즉시 런타임 A/B 시험 (현재 기기에서 바로 확인 가능)

```sh
# 1) 자동회전 즉시 해제 검증 (리부팅 없이 바로 적용, /data/system/display_settings.xml 기록)
adb shell wm fixed-to-user-rotation disabled
adb shell dumpsys window displays | grep -E 'mFixedToUserRotation|mUserRotation|mOrientationListener|mCurrentRotation|mLastSensorRotation'
# 기기를 세로/가로로 기울여 회전 및 터치/펜 좌표 일치 확인
# 원복 시: adb shell wm fixed-to-user-rotation default

# 2) SurfaceFlinger Stage 1 속성 라이브 시험 (root / ro.debuggable=1 환경)
adb root
adb shell setprop debug.sf.late.sf.duration 4500000
adb shell setprop debug.sf.early.sf.duration 6500000
adb shell setprop debug.sf.earlyGl.sf.duration 9500000
adb shell setprop debug.sf.late.app.duration -1
adb shell setprop debug.sf.early.app.duration -1
adb shell setprop debug.sf.earlyGl.app.duration -1
adb shell setprop debug.sf.auto_latch_unsignaled 1
adb shell setprop debug.sf.predict_hwc_composition_strategy 1
# SurfaceFlinger 재시작으로 새 WorkDuration 반영 (UI 1회 재초기화됨)
adb shell "stop && start"
```

### 4.2 리플래시(패치 이미지 부팅) 후 전체 검증

```sh
# 1) 속성 적용 확인
adb shell getprop config.override_forced_orient
adb shell getprop ro.surface_flinger.set_idle_timer_ms
adb shell getprop ro.surface_flinger.display_update_imminent_timeout_ms
adb shell getprop ro.surface_flinger.primary_display_orientation
adb shell getprop ro.bootanim.set_orientation_logical_0
adb shell getprop ro.setupwizard.rotation_locked
adb shell 'for k in late.sf.duration early.sf.duration earlyGl.sf.duration late.app.duration early.app.duration earlyGl.app.duration auto_latch_unsignaled predict_hwc_composition_strategy enable_gl_backpressure; do echo "$k=$(getprop debug.sf.$k)"; done'

# 2) 자동회전 & OrientationListener 활성 확인
# (이전 테스트에서 display_settings.xml에 고정값이 남았다면 먼저 default로 초기화)
adb shell wm fixed-to-user-rotation default
adb shell dumpsys window displays | grep -E 'mFixedToUserRotation|mDefaultFixedToUserRotation|mSupportAutoRotation|mAllowAllRotations|mEnabled=|mProposedRotation|mUserRotation'
# 기대값: mDefaultFixedToUserRotation=false, mFixedToUserRotation=default(false), OrientationListener mEnabled=true

# 3) 144Hz WorkDuration & 프레임 드롭 카운터 측정
adb shell dumpsys SurfaceFlinger | grep -E 'refresh-rate|Total missed|HWC missed|GPU missed|VSYNC|app phase|sf phase|late|early|earlyGl|auto_latch_unsignaled|backpressure'
# 기준선 초기화 후 60초간 스크롤/창 이동/앱 전환 수행 뒤 재측정:
adb shell dumpsys gfxinfo com.android.systemui reset
adb shell dumpsys gfxinfo com.google.android.apps.nexuslauncher reset
# (60초 조작 후)
adb shell dumpsys gfxinfo com.android.systemui | grep -E 'Total frames|Janky frames|50th|90th|95th|99th'
adb shell dumpsys gfxinfo com.google.android.apps.nexuslauncher | grep -E 'Total frames|Janky frames|50th|90th|95th|99th'
adb shell dumpsys SurfaceFlinger | grep -E 'Total missed|HWC missed|GPU missed'

# 4) Stage 1 이후에도 GPU missed가 높을 때만 Stage 2(GL backpressure off) A/B 비교
adb shell setprop debug.sf.enable_gl_backpressure 0
adb shell "stop && start"
```
