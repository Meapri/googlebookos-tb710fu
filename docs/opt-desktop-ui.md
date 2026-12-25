# TB710FU Googlebook OS Desktop UI 스케일링 · 윈도잉 · 렌더링 · 블로트 정리 감사

대상 이미지는 `googlebookos-tb710fu-alpha1-r2-device-20261021` (Android 17 `CL3B.260622.276.R2`, donor: `Dell/mica` `XPS Googlebook` + Lenovo TB710FU `vendor` Android 14 / SM8650Q Adreno 750)이다. 모든 수치는 R2 실제 이미지(`system`, `product`, `system_ext`, `vendor`)와 실기기 라이브 감사 결과를 대조해 확인했다. 패치 및 드롭인 설정은 [patches/tb710fu/opt/desktop-ui/](../patches/tb710fu/opt/desktop-ui/README.md)에만 분리했다.

---

## 1. 핵심 감사 요약 (실기기 라이브 진단 연계)

| 영역 | R2 실제 상태 (근거 경로) | 실기기 영향 / 문제 | 권장 조치 |
| --- | --- | --- | --- |
| **자동 회전 잠금** | `/system/etc/permissions/features.xml:74`의 `android.hardware.type.pc` → `services.jar!classes3.dex` `DisplayRotation.configure()`가 `mDefaultFixedToUserRotation=true` 설정 | `accelerometer_rotation=1`이어도 90° 고정 (`mFixedToUserRotation=true`) | **`01-unlock-auto-rotation.patch`** (`config.override_forced_orient=true`) 또는 런타임 `wm fixed-to-user-rotation disabled` |
| **DPI · 스케일링** | `/vendor/bin/init.qcom.early_boot.sh:78` (`#OTOPAZV-105 modify density from 640 to 340` 주석 아래 `400` 설정) → `init.qcom.rc:113` `ro.sf.lcd_density=400` | 11.1" `3200×2000` (물리 **340.0 PPI**)에서 `400 dpi`는 `1280×800 dp`(117.6% 확대). 화면 크롬이 세로 16.5% 점유 | 터치+키보드 겸용 **`360 dpi` (`1422×889 dp`)** 권장. 런타임 `wm density 360` 선검증 후 `02-density-360dpi.patch` 적용 |
| **창 제어 버튼 크기** | `FrameworkDesktopOverlay.apk` 헤더 `40dp`(기본 48dp), `SystemUIDesktopOverlay.apk` 창 제어 버튼 **`32dp`**(기본 48dp) | `400 dpi`에서 버튼 `6.0 mm`, `340 dpi`에서 `5.1 mm`로 손가락 터치 시 협소 (13–14" 마우스 노트북 기준) | `360 dpi` 유지(`5.4 mm`)로 마우스·펜·터치 균형 확보. `340/320 dpi`는 키보드+터치패드 전용 시에만 권장 |
| **Serviceability / Factory Diagnostics 크래시** | `com.android.desktop.serviceability` + `com.google.android.factory.diagnostics`가 `vendor.google.libraries.desktop.serviceability.jar` 통해 `VendorServiceabilityService`(Dell donor `/vendor` 전용) 바인딩 | 실기기에서 `Factory Diagnostics` / `com.android.desktop.serviceability` **2회 연속 크래시** (19:07:07, 19:07:19) | **`gb-tb710fu-desktop-bloat-guard.xml`**로 컴포넌트 비활성화 + 신규 사용자 설치 차단 |
| **Google Desktop Tips 고쟁크** | `/product/priv-app/DesktopTips` (`com.google.android.desktop.tips`, Media3 ExoPlayer + Glance 위젯 + WorkManager 포함) | 실기기에서 **23,895프레임, 60.07% 쟁크, CPU 23% 소모** | **`gb-tb710fu-disable-desktop-tips.xml`**(옵션) 또는 런타임 `pm disable-user` |
| **Dell / Glowbar 블로트** | `/product/priv-app/{DellDiagnosticsStub,DellRepairStub,DellSupportAssistStub,glowbar_disco,PostManufacturingPrebuilt}` 및 `/product/etc/sysconfig/preinstalled-packages-*.xml` 5개 | TB710FU에 없는 Dell RMA/SupportAssist 스텁, 라이트바 이스터에그(`glowbar_disco`, `CONTROL_DEVICE_LIGHTS`·`RECORD_AUDIO` 요청), 부팅 리시버 상주 | **`gb-tb710fu-desktop-bloat-guard.xml`** + **`03-product-sysconfig-strip-dell-glowbar.patch`** |
| **주사율 · 렌더링** | `vendor/build.prop` `ro.hwui.use_vulkan=true`, UBWC ON, 클라이언트 합성 캐시 ON. `vendor/overlay/FrameworksResTarget_Vendor.apk`(priority 500, `vendor > product`)가 `config_defaultRefreshRate=144`, `vendor/build.prop:401`이 `disable_idle_fps_switch=1` | Adreno 750 + Vulkan HWUI는 정상 구성. 배경 블러는 꺼져 있고 창 그림자(`config_enableSurfaceShadow=true`)만 활성. 단, 144Hz 상시 고정은 `3200×2000` 전력·발열 증가 요인 | `build.prop`에 검증 안 된 `debug.hwui.*`·`skiavk` 강제 금지. 런타임 `min_refresh_rate`/`peak_refresh_rate` 및 애니메이션 배율만 안전 튜닝 |

---

## 2. DPI · 스케일링 및 터치 인체공학 분석 (`400` vs `360` vs `340` vs `320`)

TB710FU 디스플레이는 11.1인치 `3200×2000` (16:10)으로, 정확한 물리 밀도는 $\sqrt{3200^2 + 2000^2}/11.1 = \mathbf{340.0\text{ PPI}}$ (`13.38 px/mm`)다.

### R2 기본값 출처
`system/build.prop`, `product/etc/build.prop`, `system_ext/etc/build.prop`, `vendor/build.prop` 어디에도 `ro.sf.lcd_density`가 직접 적혀 있지 않다. 대신 부팅 시 `/vendor/etc/init/hw/init.qcom.rc:113`이 `on early-boot`에서 `/vendor/bin/init.qcom.early_boot.sh`가 설정한 `vendor.display.lcd_density`를 write-once 속성 `ro.sf.lcd_density`로 복사한다.
- `/vendor/bin/init.qcom.early_boot.sh:76–78`:
  ```sh
  if [ $fb_width -ge 1600 ]; then
     #OTOPAZV-105 modify density from 640 to 340 xiefan
     setprop vendor.display.lcd_density 400
  ```
- Lenovo가 원래 물리 PPI와 일치하는 `340`을 검토했다가 ZUI 태블릿 UI 기준으로 `400`으로 올린 흔적이 남아 있다. `init`이 `/product/etc/build.prop`을 `early-boot`보다 먼저 적재하므로, `product/etc/build.prop`에 `ro.sf.lcd_density=360`을 넣으면 `init.qcom.rc:113`보다 먼저 고정된다.

### 밀도별 논리 해상도 · 물리 크기 · 크롬 비율 비교

R2 오버레이 실측 크롬 높이: 상단 상태 표시줄 `36dp` (`FrameworkDesktopOverlay`), 하단 고정 작업 표시줄 `56dp` (`framework-res` `taskbar_frame_height`, 올앱스 버튼 `48dp`), 프리폼 창 제목 표시줄 `40dp` (`FrameworkDesktopOverlay`, 기본 `48dp`에서 축소) → **세로 크롬 합계 `132dp`**. 창 제어 버튼(최소화/최대화/닫기)은 `SystemUIDesktopOverlay`가 기본 `48dp`에서 **`32dp`**로 축소했다.

| DPI | 배율 (`px/dp`) | 논리 해상도 (`dp`) | 물리 크기 대비 (`340` 기준) | `40dp` 창 헤더 | `32dp` 창 버튼 (권장 ≥7.6mm) | 세로 크롬 점유율 (`132dp`) | 주요 분기(`sw` / Settings 2분할 `796dp`) | 추천 용도 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| **400** (R2 기본) | `2.50×` | `1280 × 800` | 117.6% | `7.47 mm` | `5.98 mm` | 16.5% (유효 `668dp`) | `sw800dp` (세로 2분할 `796dp` 아슬아슬) | 순수 손가락 터치 중심 태블릿 |
| **360** (**권장**) | `2.25×` (`9/4`) | **`1422 × 889`** | **105.9%** | `6.72 mm` | `5.38 mm` | **14.8%** (유효 `757dp`) | `sw889dp` (`sw900dp` 미만 유지, 2분할 여유) | **태블릿+키보드/펜 겸용 균형점** (+23.5% 작업 면적) |
| **340** (물리 1:1) | `2.125×` (`17/8`) | `1506 × 941` | 100.0% | `6.35 mm` | `5.08 mm` | 14.0% (유효 `809dp`) | `sw941dp` (`sw900dp` 진입 → `nav_bar` `56dp`) | 키보드+터치패드/펜 상시 사용 시 (비표준 배율) |
| **320** (`xhdpi`) | `2.00×` (정수) | `1600 × 1000` | 94.1% | `5.98 mm` | `4.78 mm` | 13.2% (유효 `868dp`) | `sw1000dp` (정수 2px 스케일, 글자 매우 작음) | 데스크톱/IDE 전용 (맨손 터치 비권장) |

> **결론**: `SystemUIDesktopOverlay`의 `32dp` 창 버튼과 `40dp` 헤더 때문에 `340/320 dpi`에서는 맨손 터치 오조작이 급격히 늘어난다. **`360 dpi` (`1422×889 dp`)**가 나란히 2창 분할(`~711dp`씩)과 터치/펜 조작성을 동시에 만족하는 최적 타협점이다. 먼저 ADB `wm density 360`으로 1~2일 체감 확인 후 `02-density-360dpi.patch` 채택을 권장한다.

---

## 3. 자동 회전 잠금 (`mFixedToUserRotation=true`) 원인 및 해결

`services.jar!classes3.dex`의 `com.android.server.wm.DisplayRotation.configure(int, int)` (`0x53b2da–0x53b356`)를 역어셈블해 확인한 로직은 다음과 같다.

```java
boolean isCar = pm.hasSystemFeature("android.hardware.type.automotive");
boolean isTv  = pm.hasSystemFeature("android.software.leanback");
mDefaultFixedToUserRotation =
    (isCar || isTv || mService.mIsPc || !mDisplayContent.shouldRotateWithContent())
    && !"true".equals(SystemProperties.get("config.override_forced_orient"));
```

1. R2 `/system/etc/permissions/features.xml:74`가 `<feature name="android.hardware.type.pc" />`를 선언하므로 `mService.mIsPc == true`가 된다.
2. `config.override_forced_orient`가 미설정이므로 `mDefaultFixedToUserRotation = true`로 고정된다.
3. `DisplayRotation.isFixedToUserRotation()` (`0x539afc`)은 `mFixedToUserRotation == 0 (DEFAULT)`일 때 `mDefaultFixedToUserRotation`을 그대로 반환하므로, 사용자가 `accelerometer_rotation=1`을 켜도 화면이 90°(PC 기본 가로)에 잠긴다.
4. `plat_property_contexts`는 `config.` 접두사를 `u:object_r:config_prop:s0`로 허용한다. 따라서 `android.hardware.type.pc`를 제거해 데스크톱 기능을 깨뜨리지 않고도 **`config.override_forced_orient=true`** 한 줄(`01-unlock-auto-rotation.patch`)만으로 자동 회전을 정상 복구할 수 있다. 런타임에서는 `adb shell wm fixed-to-user-rotation disabled`로 즉시 동일 효과를 얻는다.

---

## 4. 오버레이 · 프리폼 윈도잉 · 앱 호환성 감사

| 오버레이 APK (파티션 · 우선순위) | 주요 설정값 | TB710FU 적합성 평가 |
| --- | --- | --- |
| `FrameworkDesktopOverlay.apk` (`product`, priority `200`, target `android`) | `config_isDesktopModeSupported=true`, `config_canInternalDisplayHostDesktops=true`, `config_enterDesktopByDefaultOnFreeformDisplay=true`, `config_showHomeBehindDesktop=true`, `config_enableSurfaceShadow=true`, `config_displayColorFadeDisabled=true`, `desktop_view_default_header_height=40dp`, `status_bar_height_default=36dp`, `config_lidControlsSleep=true`, `config_desktopLaunchInFullscreenPackages` (26개 게임) | 데스크톱 핵심 기능 정상. `config_maxDesktopWindowingDesks=4`, `config_maxDesktopWindowingActiveTasks=0`(무제한). `config_defaultRefreshRate=0`/`Peak=1000`은 아래 vendor 오버레이에 덮임 |
| `SystemUIDesktopOverlay.apk` (`product`, priority `1`, target `com.android.systemui`) | `config_useDesktopStatusBar=true`, `config_isDesktopForFalsingPurposes=true`, `config_statusBarTapToExpandShade=true`, `config_enableTwoFingerSwipeDownShade=false`, `config_supportBlurredWallpaper=false`, `config_wallpaperZoomEnabled=false`, `desktop_mode_header_window_control_button_size=32dp`, `config_showKeyboardBacklightShortcutHint=true`, **`config_chargingFastThreshold=45000000` (45W)**, **`config_chargingSlowlyThreshold=40000000` (40W)** | **노트북 유산 주의**: ① 창 버튼 `32dp`(터치 협소), ② 백라이트 단축키 힌트(TB710FU 키보드 백라이트 없음), ③ 40W 미만 충전기에서 "느리게 충전 중" 오경고 가능(태블릿 20~30W PD 충전기 사용 시 인지 필요) |
| `NexusLauncherOverlayDesktop.apk` (`product`, priority `2`, target `nexuslauncher`) | `desktop_form_factor=true`, `reduce_workspace_blur_usage=true`, `pref_add_icon_to_home_default=false`, `taskbar_all_apps_button_height_persistent=48dp` / `transient=57dp`, `default_workspace_5x8`·`6x5` | 작업 표시줄·블러 절감 설정 적절. 별도 패치 불필요 |
| `SettingsProviderDesktopOverlay.apk` (`product`, priority `5`, target `providers.settings`) | `def_screen_brightness_automatic_mode=true`, `def_sound_effects_enabled=false`, `def_lock_screen_show_notifications=0`, **`def_screen_off_timeout=600000` (10분)** | 10분 화면 꺼짐은 노트북 기준이므로 태블릿 배터리 사용 시 런타임 `screen_off_timeout` 120000~300000 ms 권장 |
| `LargeScreenConfigOverlay.apk` (`product`, priority `1`, target `android`) | `config_appCompatUserAppAspectRatioSettingsIsEnabled=true`, `config_appCompatUserAppAspectRatioFullscreenIsEnabled=true`, `config_letterboxIsPolicyForIgnoringRequestedOrientationEnabled=true`, `config_letterboxIsSplitScreenAspectRatioForUnresizableAppsEnabled=true`, `config_fixedOrientationLetterboxAspectRatio=1.333` | 세로 고정 앱 리사이즈/비율 호환성 모두 활성 (`product/etc/build.prop` `persist.wm.extensions.enabled=true`, `persist.settings.large_screen_opt.enabled=true`와 일치) |
| `SettingsDesktopOverlay.apk` & `SettingsDesktopMicaOverlay.apk` (`product`, target `com.android.settings`) | 2분할 `split_ratio=0.33`, `split_min_cur_dp=796`, `primary_pane_max_width_dp=468`. `MicaOverlay`는 `config_show_regulatory_info=true` + Dell Mica 규제 라벨 PNG 포함 | `MicaOverlay`는 설정 > 규제 정보에 Dell 이미지를 노출하지만 실행 안정성에는 무해 |
| `FrameworksResTarget_Vendor.apk` (`vendor`, priority `500`, `vendor > product`) | **`config_defaultRefreshRate=144`**, **`config_defaultPeakRefreshRate=240`**, `rounded_corner_radius=0dp`, `config_defaultPinnerServiceFiles` (`libhwui.so`, `libllvm-qgl.so` 등 8개) | `partition_order.xml`상 `vendor`가 `product`보다 우선하므로 기본 주사율이 144Hz로 올라감 |

---

## 5. HWUI · Skia · GPU 렌더링 · 블러 · 주사율 · 애니메이션 감사

1. **HWUI / GPU 파이프라인 (Adreno 750)**
   - `/vendor/build.prop:104` 및 `/vendor/etc/init/init.qti.graphics.rc:18–22`: `ro.hwui.use_vulkan=true`, `ro.hardware.vulkan=adreno`, `ro.hardware.egl=adreno`, `vendor.gralloc.disable_ubwc=0`.
   - `/system/build.prop`, `/product/etc/build.prop`, `/system_ext/etc/build.prop`에는 별도의 `debug.hwui.*` / `ro.hwui.*` 덮어쓰기가 없다.
   - SurfaceFlinger(`/vendor/build.prop:365–399` + `/vendor/etc/display/advanced_sf_offsets.xml` Device v4): `debug.sf.disable_client_composition_cache=0`(유지), `debug.sf.latch_unsignaled=1`, `debug.sf.enable_gl_backpressure=1`, `debug.sf.use_phase_offsets_as_durations=1` (`app=11.33ms`, `sf=5.33ms`; 144Hz 시 `advanced_sf_offsets.xml`에서 `AppDuration=10.33ms`, `SfDuration=149%`).
   - **주의**: `vendor` HAL이 Android 14(API 34)이므로 `debug.renderengine.backend=skiavk`나 검증되지 않은 `debug.hwui.*`를 `build.prop`에 고정하지 않는다. 현재 Vulkan HWUI + 클라이언트 합성 캐시 구성이 이미 최적에 가깝다.
2. **블러 · 그림자 비용**
   - `ro.surface_flinger.supports_background_blur`는 4개 `build.prop` 모두 미설정(비활성). `SystemUIDesktopOverlay`는 `config_supportBlurredWallpaper=false`, `config_wallpaperZoomEnabled=false`, `config_translucentStandalonePowerMenu=false`로 배경 블러를 껐고, `NexusLauncherOverlayDesktop`도 `reduce_workspace_blur_usage=true`를 켠다.
   - 반면 `FrameworkDesktopOverlay`는 `config_enableSurfaceShadow=true`로 프리폼 창 그림자를 켠다. 다중 창을 많이 띄울 때 GPU 부하가 느껴지면 런타임 `settings put global disable_window_blurs 1`로 앱 요청 블러까지 차단할 수 있다.
3. **주사율 · 애니메이션 체감 최적화**
   - `vendor/overlay/FrameworksResTarget_Vendor.apk` (`config_defaultRefreshRate=144`)와 `vendor/build.prop:401` (`vendor.display.disable_idle_fps_switch=1`) 조합 때문에, `system/build.prop:133`에 `ro.surface_flinger.set_idle_timer_ms=1000`이 있어도 정적 데스크톱 화면에서 144Hz가 유지될 수 있다(`3200×2000` = 640만 픽셀/프레임).
   - 런타임 `settings put system min_refresh_rate 60.0` + `peak_refresh_rate 120.0`(또는 `144.0`)과 애니메이션 배율 `0.75`~`0.5`(기본 `1.0`)를 병행하면 발열·배터리 부담을 낮추면서 창 전환 반응성을 높일 수 있다.

---

## 6. Serviceability 크래시 · Desktop Tips 쟁크 · Dell/Glowbar 블로트 정리

### 원인 규명 (바이너리·매니페스트 근거)
1. **`com.android.desktop.serviceability` & `Factory Diagnostics` (`com.google.android.factory.diagnostics`) 크래시**
   - `/system/framework/vendor.google.libraries.desktop.serviceability.jar`의 `ServiceabilityManager`는 `com.android.desktop.serviceability.ServiceabilityService`와 함께 **`vendor.google.desktop.serviceability.VendorServiceabilityService`**를 바인딩한다.
   - `com.android.desktop.serviceability.apk` (`sharedUserId="android.uid.system"`)는 Dell Mica donor `/vendor`에만 존재하는 `vendor/etc/serviceability/i2c_allowed_list.binpb`, EC, GSC, VPD, 팬 제어기 등을 호출한다.
   - TB710FU는 Lenovo 순정 `/vendor`를 유지하므로 `vendor.google.desktop.serviceability`가 존재하지 않으며, Settings/부팅 중 `Factory Diagnostics` (`HardwareInfoProvider`·`SettingsDiagnosticsActivity` 등)가 서비스 바인딩을 시도할 때 크래시한다.
2. **`Google Desktop Tips` (`com.google.android.desktop.tips`)**
   - Media3 ExoPlayer, Glance 위젯 리시버 3종, WorkManager `SystemJobService`를 탑재하고 있으며, 실기기 감사에서 **23,895프레임(60.07% 쟁크), CPU 23%**를 소모했다.
3. **Dell Mica 전용 스텁 · Glowbar Disco · PostManufacturing**
   - `/product/priv-app/DellDiagnosticsStub` (`com.dell.diagnostics`), `DellRepairStub` (`com.dell.luxsharerma`), `DellSupportAssistStub` (`com.dell.supportassist.alos`): Dell 전용 Play 스텁 및 권한 선언(`REBOOT`, `SHUTDOWN`, `BIND_SERVICEABILITY_SERVICE` 등).
   - `/product/priv-app/glowbar_disco` (`com.google.desktop.glowbar`): `build_flags.json` 설명 `"Glowbar Disco Easter Egg app on Android Desktop"` — TB710FU에 없는 노트북 라이트바 LED 제어(`CONTROL_DEVICE_LIGHTS`, `RECORD_AUDIO`) 앱.
   - `/product/priv-app/PostManufacturingPrebuilt` (`com.google.android.factory.postmanufacturing`): `/system/etc/sysconfig/sysconfig_com.google.android.factory.postmanufacturing.xml`이 `stopped="false"`로 지정해 매 부팅 시 `PostmanufacturingBootCompletedReceiver`가 실행된다.

### 이미지 레벨 패치 구성 (`patches/tb710fu/opt/desktop-ui/`)
- **`01-unlock-auto-rotation.patch`** (`product/etc/build.prop`): `config.override_forced_orient=true` 추가.
- **`02-density-360dpi.patch`** (`product/etc/build.prop`, 선택): `ro.sf.lcd_density=360` 추가.
- **`gb-tb710fu-desktop-bloat-guard.xml`** (`/product/etc/sysconfig/` 드롭인, 기존 `gb-tb710fu-repair-mode-boot-guard.xml`·`gb-tb710fu-block-donor-ota.xml`과 동일 패턴):
  - `<component-override>`로 `com.android.desktop.serviceability.ServiceabilityService`, `com.google.android.factory.diagnostics`의 9개 컴포넌트, `com.google.android.factory.postmanufacturing` 부팅 리시버/서비스, `com.google.desktop.glowbar`, `com.dell.{diagnostics,luxsharerma}` 라이선스 액티비티를 **기존 `/data` 유지 상태에서도 즉시 비활성화**.
  - `<install-in-user-type>` `<do-not-install-in>`으로 신규 사용자 생성 시 Dell 3종·`glowbar`·공장 진단 패키지 설치 차단.
- **`gb-tb710fu-disable-desktop-tips.xml`** (`/product/etc/sysconfig/` 드롭인, 옵션): `com.google.android.desktop.tips`의 액티비티·딥링크·위젯 리시버·Glance·WorkManager 비활성화 및 `stopped="true"` 설정.
- **`03-product-sysconfig-strip-dell-glowbar.patch`** (선택): `/product/etc/sysconfig/preinstalled-packages-{com.dell.*,glowbar_disco,merged-product}.xml` 5개 파일에서 Dell/Glowbar `<install-in>`을 `<do-not-install-in>`으로 직접 정리.

---

## 7. 정확한 패치 Diff 요약

### `01-unlock-auto-rotation.patch`
```diff
--- a/product/etc/build.prop
+++ b/product/etc/build.prop
@@ -176,4 +176,7 @@
 remote_provisioning.strongbox.rkp_only=1
 android.transparency.roots_url=https://android.googleapis.com/attestation/root
 persist.wm.extensions.enabled=true
+# TB710FU tablet: unblock accelerometer auto-rotation when android.hardware.type.pc
+# is present (DisplayRotation.configure checks config.override_forced_orient=true).
+config.override_forced_orient=true
 setupwizard.theme=glif_expressive
```

### `02-density-360dpi.patch` (선택)
```diff
--- a/product/etc/build.prop
+++ b/product/etc/build.prop
@@ -199,4 +199,7 @@
 traced.relay_producer_port=vsock://-1:2010
 persist.wm.extensions.activity_embedding_guard_with_android_15=false
 persist.settings.large_screen_opt.enabled=true
+# TB710FU 11.1" 3200x2000 (340 PPI): 360 dpi (2.25x, 1422x889 dp) balances
+# desktop workspace density with touch target size; wins over vendor early-boot 400.
+ro.sf.lcd_density=360
 ro.boot.vendor.overlay.theme=com.android.internal.systemui.navbar.gestural;com.google.android.systemui.gxoverlay
```

---

## 8. 가역적 ADB 런타임 시험 및 복구 명령어

리팩 없이 현재 부팅된 R2 태블릿에서 바로 시험하고, 마음에 들지 않으면 한 줄로 원복할 수 있다. (HSUM 환경이므로 `--user current`를 명시한다.)

### 8.1 현재 상태 점검 (읽기 전용)
```sh
adb shell getprop ro.sf.lcd_density
adb shell wm size && adb shell wm density
adb shell wm fixed-to-user-rotation
adb shell dumpsys display | grep -E "mFixedToUserRotation|mDefaultFixedToUserRotation|mActiveMode"
adb shell settings --user current get system accelerometer_rotation
adb shell settings --user current get system screen_off_timeout
adb shell settings --user current get global window_animation_scale
```

### 8.2 자동 회전 잠금 해제
```sh
# 적용 (즉시 반영, 재부팅 후에도 유지)
adb shell wm fixed-to-user-rotation disabled
adb shell settings --user current put system accelerometer_rotation 1

# 원복
adb shell wm fixed-to-user-rotation default
```

### 8.3 DPI 스케일링 비교 시험 (`400` → `360` / `340`)
```sh
# 권장 균형값 (1422x889 dp, 2.25x)
adb shell wm density 360

# (선택) 키보드+터치패드 전용 물리 1:1 시험 (1506x941 dp)
adb shell wm density 340

# 원복 (R2 기본 400 dpi)
adb shell wm density reset
```

### 8.4 애니메이션 · 화면 꺼짐 · 주사율 · 블러 안전 튜닝
```sh
# 적용: 반응성 향상(0.75x), 태블릿 화면 꺼짐 3분, 동적 주사율(60~120Hz 또는 144Hz), 앱 블러 차단
adb shell settings --user current put global window_animation_scale 0.75
adb shell settings --user current put global transition_animation_scale 0.75
adb shell settings --user current put global animator_duration_scale 0.75
adb shell settings --user current put system screen_off_timeout 180000
adb shell settings --user current put system min_refresh_rate 60.0
adb shell settings --user current put system peak_refresh_rate 120.0
adb shell settings --user current put global disable_window_blurs 1

# 원복 (R2 기본값 복구)
adb shell settings --user current put global window_animation_scale 1.0
adb shell settings --user current put global transition_animation_scale 1.0
adb shell settings --user current put global animator_duration_scale 1.0
adb shell settings --user current put system screen_off_timeout 600000
adb shell settings --user current delete system min_refresh_rate
adb shell settings --user current delete system peak_refresh_rate
adb shell settings --user current delete global disable_window_blurs
```

### 8.5 크래시 패키지 · Desktop Tips · Dell/Glowbar 런타임 비활성화 (즉시 복구 가능)
```sh
# 1) 크래시 원인 (Factory Diagnostics + Serviceability) & PostManufacturing
adb shell pm disable-user --user current com.google.android.factory.diagnostics
adb shell pm disable-user --user current com.google.android.factory.postmanufacturing
# 주의: com.android.desktop.serviceability는 system UID(user 0)에서도 동작하므로
#       이미지 리팩 시 gb-tb710fu-desktop-bloat-guard.xml 적용이 가장 깔끔하다.
adb shell pm disable-user --user 0 com.android.desktop.serviceability

# 2) 고쟁크·CPU 소모 앱 (Google Desktop Tips)
adb shell pm disable-user --user current com.google.android.desktop.tips
adb shell am force-stop com.google.android.desktop.tips

# 3) Dell Mica 전용 스텁 3종 & Glowbar Disco
adb shell pm disable-user --user current com.dell.diagnostics
adb shell pm disable-user --user current com.dell.luxsharerma
adb shell pm disable-user --user current com.dell.supportassist.alos
adb shell pm disable-user --user current com.google.desktop.glowbar

# 원복 (원하는 패키지만 다시 활성화)
for pkg in \
  com.google.android.factory.diagnostics \
  com.google.android.factory.postmanufacturing \
  com.google.android.desktop.tips \
  com.dell.diagnostics \
  com.dell.luxsharerma \
  com.dell.supportassist.alos \
  com.google.desktop.glowbar; do
  adb shell pm enable --user current "$pkg"
done
adb shell pm enable --user 0 com.android.desktop.serviceability
```

### 8.6 적용 후 검증 명령어
```sh
# 크래시 및 쟁크 재측정
adb shell dumpsys gfxinfo com.google.android.apps.nexuslauncher framestats | head -n 40
adb shell logcat -b crash -d | grep -E "serviceability|diagnostics|VendorServiceability" || echo "NO_CRASH"
adb shell dumpsys window displays | grep -E "mFixedToUserRotation|cur=|app="
```
