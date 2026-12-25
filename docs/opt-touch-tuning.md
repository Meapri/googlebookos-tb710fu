# TB710FU Googlebook OS 터치감·입력 지연·엣지/팜 리젝션·터치패드 튜닝 가이드

Phase-2 실기기(12GB ROW TB710FU, `3200×2000 @ 144 Hz`)에서 보고된 **"터치감 등이 좀 이상하다"** 증상에 대해, 순정 ROW `059`(`ZUI 17.5.04.059_ST_260327`) vs R2(`CL3B.260622.276.R2`) 이미지 대조, 커널 모듈(`nt36532_ts.ko`, `lenovo_keyboard.ko`) 및 HAL/프레임워크(`vendor.lenovo.hardware.touchscreen-service`, `libinputflinger.so`, `FrameworkDesktopOverlay.apk`) 역분석, 그리고 실기기 텔레메트리를 교차 검증한 결과와 안전 패치 초안이다.

패치 파일 위치: [`patches/tb710fu/opt/touch/`](../patches/tb710fu/opt/touch/README.md)

---

## 1. 핵심 원인 요약 (증거 기반 5가지)

| # | 원인 | 실기기/바이너리 증거 | 체감 증상 |
| --- | --- | --- | --- |
| **1** | **144 Hz 패널에 60 Hz용 SurfaceFlinger Phase Duration + GL Backpressure + 데스크톱 블러/발열 스로틀링** | 실측: `144.00 Hz`(6.94 ms 예산)에서 SystemUI **44.34% 쟁크**(중앙값 13 ms, P95 34 ms), `High input latency: 1377`, SF GPU missed **26,104**, Thermal **SEVERE (46.7 °C > 46.5 °C)**. `/vendor/build.prop:379–390`이 `app.duration=11333333` + `sf.duration=5333333` = **16.67 ms(60 Hz)**, `enable_gl_backpressure=1` 고정. R2는 순정 `/system/build.prop`의 `supports_background_blur=0`, `blur.appLaunch=0`, HWUI 캐시 설정이 빠지고 `FrameworkDesktopOverlay.apk`가 `config_defaultPeakRefreshRate=1000`(상시 144 Hz), `config_enableSurfaceShadow=true`를 켠다. | 스크롤·드래그가 밀리고 둔함(2~3 VSYNC 지연 + 쟁크 스터터), 기기 발열 시 터치 반응 급락 |
| **2** | **Novatek `nt36532_ts.ko` `/proc/*` 미초기화 (세로 0° 고정 + 기본 리포트 임계값)** | `nt36532_ts.ko` 프로브(`0x30e8`, `0x3100`)는 `/proc/panel_direction=0`(세로 0°, FW `0xBA`), `/proc/report_threshold=0`(FW `0x75 0x02`)으로 초기화. R2에는 `ITouchscreen` AIDL 클라이언트(ZUI 서비스)가 없어 가로(`ORIENTATION_270`)에서도 엣지 리젝션이 **90° 어긋난 세로 기준**으로 동작. | 가로 파지 시 상·하단/태스크바 근처 엣지 오작동 또는 터치 먹힘, 미세 드래그/가벼운 탭 둔감 |
| **3** | **`NVTCapacitiveTouchScreen` IDC 부재 → `GeometricScale: 0.100`으로 접촉 면적 10배 축소** | 실측 `dumpsys input`: `ConfigurationFile: <none>`, `GeometricScale: 0.100`, raw `0..20000 × 0..32000`. `nt36532_ts.ko`(`0x29b0–0x2a08`)는 좌표를 10배 서브픽셀로 보고하지만 `ABS_MT_TOUCH_MAJOR`는 `0..255` 펌웨어 단위로 보고. `geometric` 기본 보정이 이를 `0.100`배 축소해 손가락이 `~1 px`, 손바닥도 최대 `25.5 px`로 전달됨. | Android `UnwantedInteractionBlocker`(네이티브 팜 리젝션)와 핀치 줌 임계값(`48 dp`)이 정상 접촉 크기를 인식 못함 |
| **4** | **Desktop 모드 UI 밀도·스크롤 부스트 부재** | 순정은 `ro.build.characteristics=tablet` + `ro.config.lgsi.input_fling.boost_velocity=100` / `input_scroll.boost_distance=100` + Lenovo `libinputreader.so`(`setOneFingerEdgeParamter`) 보유. R2는 `desktop` 모드 + AOSP 기본 `ViewConfiguration`(`TouchSlop=8dp`, `ScrollFriction=0.015`, `FlingVelocity=50..8000dp`)만 사용. | 순정 ZUI 대비 스크롤 감속이 짧고 묵직하게 느껴짐(원인 1의 쟁크와 결합 시 증폭) |
| **5** | **포고 터치패드 커널 resolution=0 버그 및 `17ef:6271` 공용 IDC 충돌** | `lenovo_keyboard.ko` `lenovo_kb_touchpad_init`(`0x4708–0x47a0`)이 `ABS_MT_POSITION_X/Y`(`0..3199`, `0..1999`)의 `resolution`을 **`0`**으로 두고 `ABS_X/Y`에 잘못 `3199`/`1999`를 기록. R2 `libinputflinger.so` `createHardwareProperties`(`0x245840`)는 `ABS_MT_POSITION_X/Y`의 resolution만 읽어 `res_x=0, res_y=0`(기본 DPI 폴백)으로 동작. | 터치패드 포인터/스크롤 물리 비율 부정확, 정지 시 커서 미세 흔들림 또는 손가락 뗄 때 튐 가능 |

---

## 2. `nt36532_ts.ko` `/proc/*` 역분석 결과 (정확한 명령·범위·지속성)

`nt36532_ts.ko`와 `/vendor/bin/hw/vendor.lenovo.hardware.touchscreen-service`(`.gnu_debugdata` 심볼 + `.data` 포인터 테이블) 대조로 모든 노드의 용도와 SPI 명령을 확정했다.

| `/proc` 노드 | `ITouchscreen` HAL 메서드 | 기본값 (`probe`) | 허용값 및 Novatek FW SPI 명령 | 절전 복귀 유지 (`nvt_restore_cmd_func`) | 권장 튜닝 |
| --- | --- | :---: | --- | :---: | --- |
| `/proc/panel_direction` | `setEdgeInhibition(Angle)` | `0` | `0`→`0xBA`(0° 세로), `1`→`0xBC`(90° Right-Up), `2`→`0xBD`(180°), **`3`→`0xBB`(270° Left-Up)** | **자동 재전송** (`0x522c`) | **`3`** (`ORIENTATION_270` 일치; 반대 가로 파지 시 `1` 비교) |
| `/proc/report_threshold` | `setTapSensitivity(int)` | `0` | `0`→`[0x75, 0x02]`(기본), **`1`→`[0x75, 0x01]`(최소 임계값/고감도)**, `2`→`0x03`, `3`→`0x04` | **자동 재전송** (`0x5280`) | **`1`** (탭·미세 드래그 반응 향상; 오터치 시 `0` 유지) |
| `/proc/game_mode` | `setBigPalm(int)` | `0` | `0..5` → `[0x79, sub]` (`0→0, 1→2, 2→4, 3→1, 4→3, 5→5`) | **자동 재전송** (`0x5250`) | 기본 **`0`** 유지, 실기에서 `1`/`3` A/B 검증 후 선택 |
| `/proc/game_edge` | `setCornerInhibition(int)` | `0` | `0..3` → `[0x7f, 0x02, val]` (모서리 억제 강도) | **자동 재전송** (`0x528c`) | 기본 **`0`**, 모서리 오터치 시 `1` A/B 검증 |
| `/proc/edge_grid_zone` | `setEdgeGridZone(string)` | `0,0,0,0` | `"%d,%d,%d,%d"`(`u8,u8,u16,u16`) → 9B `[0x50,0x7f,0x01,a,b,c_lo,c_hi,d_lo,d_hi]` | **자동 재전송** (`0x5238`) | 기본 `0,0,0,0` 유지 |
| `/proc/gesture_control` | `setDoubleGesture(bool)` | — | **`nt36532_ts.ko` `nvt_extra_proc_init`에서 생성하지 않음** (공용 RC 템플릿 잔여) | — | 건드리지 않음 |

> **핵심 장점**: `nt36532_ts.ko`의 `nvt_restore_cmd_func`(`0x5204`)와 ESD 복구 경로(`0x3dd8`)가 커널 `ts` 구조체에 저장된 `panel_direction`, `report_threshold`, `game_mode`, `game_edge`, `edge_grid_zone` 값을 **화면 켜짐/절전 복귀 때마다 자동으로 IC에 재전송**한다. 따라서 부팅 시 한 번만 기록하면 절전 후에도 초기화되지 않는다.
> 또한 `ABS_MT_PRESSURE`는 `nvt_ts_probe`(`0x2990`)에서 `min=0, max=1`로 선언되고 `nvt_ts_work_func`(`0x3f10`)에서 접촉 시 `1`, 해제 시 `0`을 고정 보고하므로 `touch.pressure.calibration: physical`은 이미 정상(`1.0`)이다.

---

## 3. `Vendor_17ef_Product_6271.idc` vs `NVTCapacitiveTouchScreen` 동작 차이

1. **검색 우선순위와 내장/외장 분류** (R2 `libinput.so` / AOSP `InputDevice.cpp`):
   - 검색 순서: `Vendor_VID_Product_PID_Version.idc` → `Vendor_VID_Product_PID.idc` → `<정규화 장치명>.idc`.
   - **`NVTCapacitiveTouchScreen`**: SPI 버스(`0x001c`), VID/PID `0000:0000`이므로 **장치명 파일(`/system/usr/idc/NVTCapacitiveTouchScreen.idc`)로만 매칭**되며 항상 `device.internal = 1`(내장 화면, `OrientationAware: true`)이다.
   - **`17ef:6271` 포고 키보드·터치패드**: `lenovo_keyboard.ko`가 두 노드(`... Keyboard`, `... Touchpad`) 모두에 동일한 `BUS_HOST(0019)`, `17ef:6271`, 버전 `0010`을 부여한다.
2. **왜 `Vendor_17ef_Product_6271.idc` (`device.internal = 0`)가 Desktop 모드에서 다르게 동작하는가**:
   - IDC가 없으면 `BUS_HOST(0019)`는 내장(`device.internal = 1`)으로 분류된다.
   - `Vendor_17ef_Product_6271.idc`에 `device.internal = 0`을 넣으면 **키보드와 터치패드 두 노드 모두 외장(External)**으로 전환되어, Desktop 모드의 덮개/절전 깨우기 정책(`FrameworkDesktopOverlay.apk`의 `config_lidControlsSleep=true`, `config_lidKeyboardAccessibility=1`), 가상 키보드 억제, 디스플레이 연결 규칙이 달라진다.
   - **중요**: `Vendor_17ef_Product_6271.idc`가 존재하면 VID/PID 우선순위 때문에 터치패드 전용 이름 파일 `Lenovo_Keyboard_Pack_For_Yoga_Tab_Touchpad.idc`는 **무시된다**. 터치패드 `gestureProp.*`만 적용하려면 공용 `Vendor_17ef_Product_6271.idc`를 빼고 `Lenovo_Keyboard_Pack_For_Yoga_Tab_Touchpad.idc`만 배치한다.

---

## 4. Before / After 패치 초안

### 4.1 SurfaceFlinger 144 Hz Phase Duration & GL Backpressure ([`vendor-sf-144hz.patch`](../patches/tb710fu/opt/touch/vendor-sf-144hz.patch))

```diff
--- a/vendor/build.prop
+++ b/vendor/build.prop
@@ -376,16 +376,17 @@
 vendor.display.disable_stc_dimming=1
 vendor.display.enable_dpps_dynamic_fps=1
 debug.sf.disable_client_composition_cache=0
-debug.sf.enable_gl_backpressure=1
+# TB710FU opt/touch: tune SF durations for 144 Hz (6.944 ms) & disable GL backpressure stalls.
+debug.sf.enable_gl_backpressure=0
 debug.sf.enable_advanced_sf_phase_offset=1
 vendor.display.disable_spec_fence=1
 vendor.display.enable_spec_fence=0
 vendor.display.vds_allow_hwc=1
 debug.sf.use_phase_offsets_as_durations=1
-debug.sf.late.app.duration=11333333
-debug.sf.early.app.duration=11333333
-debug.sf.earlyGl.app.duration=11333333
-debug.sf.early.sf.duration=5333333
-debug.sf.earlyGl.sf.duration=5333333
-debug.sf.late.sf.duration=5333333
+debug.sf.late.app.duration=6000000
+debug.sf.early.app.duration=6000000
+debug.sf.earlyGl.app.duration=6500000
+debug.sf.early.sf.duration=3500000
+debug.sf.earlyGl.sf.duration=4500000
+debug.sf.late.sf.duration=3500000
 vendor.display.enable_async_vds_creation=1
```

### 4.2 블러 비활성화 및 3200×2000 HWUI 캐시 복원 ([`system-blur-hwui.patch`](../patches/tb710fu/opt/touch/system-blur-hwui.patch))

> `hide-software-update-pref.patch`(132~135행)와 겹치지 않도록 79~84행에 배치했다.

```diff
--- a/system/build.prop
+++ b/system/build.prop
@@ -79,6 +79,21 @@
 debug.atrace.tags.enableflags=0
 persist.traced.enable=1
 ro.surface_flinger.game_default_frame_rate_override=60
+# TB710FU opt/touch: restore Stock 059 blur disable & 3200x2000 HWUI caches to cut GPU jank/heat.
+ro.surface_flinger.supports_background_blur=0
+ro.launcher.blur.appLaunch=0
+ro.hwui.texture_cache_size=72
+ro.hwui.layer_cache_size=48
+ro.hwui.r_buffer_cache_size=8
+ro.hwui.path_cache_size=32
+ro.hwui.gradient_cache_size=1
+ro.hwui.drop_shadow_cache_size=6
+ro.hwui.texture_cache_flushrate=0.4
+ro.hwui.text_small_cache_width=1024
+ro.hwui.text_small_cache_height=1024
+ro.hwui.text_large_cache_width=2048
+ro.hwui.text_large_cache_height=1024
+debug.hwui.skia_atrace_enabled=false
 persist.pcc.audit_mode.enabled=0
```

### 4.3 부팅 init `.rc` 통합 적용안 ([`init-tb710fu-touch.rc`](../patches/tb710fu/opt/touch/init-tb710fu-touch.rc))

`vendor.img`를 직접 수정하지 않고 `/system_ext/etc/init/gb-tb710fu-touch.rc`로 넣는 대안이다. `on post-fs-data`(SurfaceFlinger 기동 전)에 `debug.sf.*`를 덮어쓰고, `on property:sys.boot_completed=1`에 `/proc/panel_direction 3`과 `/proc/report_threshold 1`을 기록한다.

### 4.4 선택적 IDC 초안

- 터치스크린 접촉 면적 보정(`GeometricScale: 0.100` 우회): [`idc/NVTCapacitiveTouchScreen.idc`](../patches/tb710fu/opt/touch/idc/NVTCapacitiveTouchScreen.idc)
- 터치패드 정지 흔들림/리프트 점프 억제: [`idc/Lenovo_Keyboard_Pack_For_Yoga_Tab_Touchpad.idc`](../patches/tb710fu/opt/touch/idc/Lenovo_Keyboard_Pack_For_Yoga_Tab_Touchpad.idc)

---

## 5. 이미지 리팩 전 실기기 ADB 라이브 A/B 테스트 순서

> **반드시 한 단계씩 적용하고 체감 + 수치를 기록한 뒤 다음 단계로 진행한다.** (대부분 루트 쉘 기준; 재부팅하면 원복됨)

### 5.1 기준선(Baseline) 측정

```sh
# 1) 현재 Novatek /proc 상태, 디스플레이 밀도, SF 속성, 열 상태 확인
adb shell 'for p in panel_direction report_threshold game_mode game_edge edge_grid_zone; do echo "=== $p ==="; cat /proc/$p 2>&1; done'
adb shell 'wm size; wm density; getprop | grep -E "debug\.sf\.|surface_flinger|blur|motion_prediction"'
adb shell dumpsys thermalservice | grep -iE "Thermal Status|SKIN|mCurrent" | head -n 15

# 2) SystemUI & SF 프레임 통계 초기화 후 15초간 스크롤/창 이동 테스트
adb shell dumpsys gfxinfo com.android.systemui reset
adb shell dumpsys SurfaceFlinger --latency-clear
# ... (15초간 손가락 스크롤, 엣지 스와이프, 창 드래그 수행) ...
adb shell dumpsys gfxinfo com.android.systemui | grep -E "Janky frames|50th|90th|95th|High input latency|Frame deadline"
adb shell dumpsys SurfaceFlinger | grep -E "Total missed frames|GPU missed frames|app phase|sf phase|app duration|sf duration" | head -n 20
```

### 5.2 A/B 테스트 1 — Novatek 펌웨어 방향 및 탭 감도 (재시작 불필요, 즉시 반영)

```sh
# 가로 방향(ORIENTATION_270) 엣지 리젝션 정렬 + 최소 리포트 임계값
adb shell 'su 0 sh -c "echo 3 > /proc/panel_direction && echo 1 > /proc/report_threshold"'
adb shell 'cat /proc/panel_direction; cat /proc/report_threshold'
# 기대 출력:
#   Left Up Direction!(270 degree)
#   1

# 화면을 180도 돌려 반대 가로로 들고 있을 때는 1 (Right Up 90 degree) 비교:
# adb shell 'su 0 sh -c "echo 1 > /proc/panel_direction"'

# (선택) BigPalm / 모서리 억제 A/B 비교 (오터치가 남을 때만):
# adb shell 'su 0 sh -c "echo 1 > /proc/game_mode"'
# adb shell 'su 0 sh -c "echo 1 > /proc/game_edge"'
# 원복:
# adb shell 'su 0 sh -c "echo 0 > /proc/game_mode && echo 0 > /proc/game_edge && echo 0 > /proc/report_threshold"'
```

### 5.3 A/B 테스트 2 — 블러 차단 + 120 Hz 열/쟁크 비교 (재시작 불필요)

```sh
# 데스크톱 창/배경 블러 즉시 끄기 (GPU missed frames 및 46.7°C 발열 완화 확인)
adb shell settings put global disable_window_blurs 1

# (발열 SEVERE 지속 시) 144 Hz(6.94ms) vs 순정 기본 120 Hz(8.33ms) 쟁크 비교
adb shell settings put system peak_refresh_rate 120.0
# 144 Hz 복원:
# adb shell settings delete system peak_refresh_rate
# 블러 복원:
# adb shell settings put global disable_window_blurs 0
```

### 5.4 A/B 테스트 3 — 144 Hz SurfaceFlinger Phase Duration & GL Backpressure (SF 재시작 필요)

```sh
adb shell 'su 0 sh -c "
setprop debug.sf.enable_gl_backpressure 0
setprop debug.sf.late.app.duration 6000000
setprop debug.sf.early.app.duration 6000000
setprop debug.sf.earlyGl.app.duration 6500000
setprop debug.sf.late.sf.duration 3500000
setprop debug.sf.early.sf.duration 3500000
setprop debug.sf.earlyGl.sf.duration 4500000
stop && start
"'
# 부팅 UI 복귀 후 5.1 기준선 측정 명령을 동일하게 반복해
# High input latency / Frame deadline missed / P95 개선 폭을 비교한다.
```

### 5.5 A/B 테스트 4 — 원시 `ABS_MT_TOUCH_MAJOR` 계측 및 터치패드 확인

```sh
# 1) 손가락 끝 vs 손바닥 접촉 시 raw ABS_MT_TOUCH_MAJOR(0x30) 범위 확인 (NVTCapacitiveTouchScreen.idc scale 산출 근거)
adb shell getevent -lt /dev/input/event5 | grep -E "ABS_MT_TOUCH_MAJOR|ABS_MT_PRESSURE" | head -n 40

# 2) Motion Prediction 활성 여부 확인
adb shell getprop persist.input.enable_motion_prediction
# 필요 시 라이브 비교: adb shell 'su 0 setprop persist.input.enable_motion_prediction true'

# 3) 포고 터치패드 HardwareProperties(res_x/res_y) 및 시스템 설정 확인/조정
adb shell dumpsys input | grep -A 30 "Lenovo Keyboard Pack For Yoga Tab Touchpad"
adb shell settings --user current get system touchpad_pointer_speed
adb shell settings --user current get system touchpad_tap_to_click
adb shell settings --user current get system touchpad_natural_scrolling
# 속도 튜닝 예시 (-7 ~ +7, 기본 0):
# adb shell settings --user current put system touchpad_pointer_speed 2
```

---

## 6. 오프라인 패치 검증

```sh
python3 patches/tb710fu/opt/touch/validate.py
```

`validate.py`는 `init-tb710fu-touch.rc`의 `/proc` 경로·허용값 범위(커널 디스어셈블리 기준)와 SF 나노초 예산, 두 `.idc` 파일의 문법·허용 키(R2 `libinputflinger.so` 기준), 그리고 두 unified diff의 구조를 오프라인 검증한다. `--r2-root`를 넘기면 추출한 R2 `vendor/build.prop`·`system/build.prop`에 정방향·역방향 `git apply --no-index --check`까지 수행한다.
