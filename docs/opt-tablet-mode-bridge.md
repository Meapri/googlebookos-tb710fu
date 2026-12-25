# TB710FU 포고 키보드(`17ef:6271`) → Googlebook OS 터치/키보드 모드(`SW_TABLET_MODE`) 자동 전환 브리지

대상 기기: **Lenovo Yoga Tab (`TB710FU`)** + **Lenovo Keyboard Pack For Yoga Tab (`17ef:6271`, 포고핀 UART)**  
대상 OS: **Googlebook OS Alpha 1 R2** (Android 17 `CL3B.260622.276.R2`, donor: `Dell/mica` + TB710FU `vendor` Android 14 / SM8650Q)  
패치 산출물: [patches/tb710fu/opt/tablet-mode/](../patches/tb710fu/opt/tablet-mode/README.md)

---

## 1. 핵심 결론 및 근본 원인

R2의 프레임워크·SystemUI·커널 바이너리를 직접 역공학한 결과, **Googlebook OS의 터치(태블릿) 모드 ↔ 키보드(데스크톱/노트북) 모드 전환은 Linux 표준 `EV_SW / SW_TABLET_MODE` 스위치를 그대로 소비한다.**

현재 R2 실기기에서 포고 키보드를 분리해도 Googlebook OS가 터치/태블릿 모드로 자동 전환되지 않는 이유는 다음 두 가지가 맞물렸기 때문이다.

1. **`lenovo_keyboard.ko`가 `EV_SW / SW_TABLET_MODE`를 발행하지 않는다.**
   - 키보드 장착/탈착 시 `17ef:6271` 입력 장치 2개(키보드·터치패드)를 등록/해제하고 sysfs(`/sys/devices/platform/soc/soc:lenovo_kb/kb_connect_status`)만 갱신할 뿐 `EV_SW` 비트가 전혀 없다.
2. **스위치가 없을 때 `DesktopDeviceStateProvider`가 `DEVICE_STATE_OPEN(2)`에 영구 고정된다.**
   - `desktop-services.jar`의 `DesktopDeviceStateProvider.onSystemReady()`가 `InputManager.isInTabletMode()`를 호출하면 스위치가 없으므로 `-1`(`SW_STATE_UNKNOWN`)이 반환되고, 이를 `tabletModeOn = false`로 해석해 기기 상태를 **`DEVICE_STATE_OPEN (2, physical property 102)`**으로 고정한다.
   - `SystemUITitan.apk`의 `DesktopDisplayModeController.canDesktopFirstModeBeEnabledOnDefaultDisplay()`는 키보드/터치패드가 모두 해제된 뒤에도 `isDesktopFirstDeviceState`(`property 101/102/104`)가 `true`이면 기본 디스플레이를 `WINDOWING_MODE_FREEFORM(5)`(데스크톱 우선 모드)으로 유지한다.
   - 따라서 `/dev/uinput`(`CONFIG_INPUT_UINPUT=y` 확인 완료)으로 `EV_SW / SW_TABLET_MODE`를 주입하는 경량 제로 폴링 C 데몬을 두면 **프레임워크 APK/JAR 수정 없이** Googlebook OS 순정 모드 전환 경로 전체가 네이티브로 동작한다.

---

## 2. R2 바이너리·바이트코드 검증 근거

### 2.1 R2 커널 설정 (`boot.img` `IKCFG_ST`, offset `17,636,928`, 205,427 B)

```text
CONFIG_INPUT_EVDEV=y
CONFIG_INPUT_UINPUT=y
# CONFIG_INPUT_TABLET is not set
# CONFIG_HID_LENOVO is not set
```

- `CONFIG_INPUT_UINPUT=y`가 커널에 내장되어 있어 별도 커널 모듈 없이 `/dev/uinput` 가상 스위치 생성이 가능하다.
- `/system/etc/ueventd.rc`에서 `/dev/uinput`은 **`0660 uhid:uhid`**, `plat_file_contexts:176`에서 **`u:object_r:uhid_device:s0`**로 설정되어 있다.

### 2.2 Googlebook OS 전체 모드 전환 파이프라인 (DEX 바이트코드 근거)

```text
lenovo_keyboard.ko (17ef:6271 add/remove + kb_connect_status 1/0)
  └─▶ gb_tablet_mode_bridge (/dev/uinput: EV_SW / SW_TABLET_MODE = 0 or 1)
        └─▶ EventHub / SwitchInputMapper
              └─▶ InputManagerService (services.jar!classes2.dex)
                    ├─ isInTabletMode() [0x2f6088]: getSwitchState(-1, SOURCE_ANY(-256), SW_TABLET_MODE(1))
                    └─ notifySwitch()   [0x2f8798]: SW_TABLET_MODE_BIT(0x2) → deliverTabletModeChanged(whenNanos, inTabletMode)
                          ├─▶ DesktopDeviceStateProvider (desktop-services.jar!classes.dex)
                          │     ├─ DesktopServicesOverlay.apk가 DesktopDeviceStatePolicy$Provider 활성화
                          │     ├─ onSystemReady() [0x1388ac]: tabletModeOn = (inputManager.isInTabletMode() == 1)
                          │     ├─ onTabletModeChanged() [0x138968]: tabletModeOn 갱신 → updateDeviceState()
                          │     └─ getDeviceState() [0x138520]:
                          │           lidOpen=true, tabletModeOn=false → DEVICE_STATE_OPEN   (2, prop 102)
                          │           lidOpen=true, tabletModeOn=true  → DEVICE_STATE_TABLET (3, prop 103)
                          ├─▶ DesktopDisplayModeController (SystemUITitan.apk!classes3.dex)
                          │     ├─ deviceStateCallback$1.onDeviceStateChanged() [0x1ab0ac]:
                          │     │     isDesktopFirstDeviceState = hasProperty(101) || hasProperty(104) || hasProperty(102)
                          │     │     (DEVICE_STATE_TABLET의 prop 103은 제외 → false!)
                          │     ├─ canDesktopFirstModeBeEnabledOnDefaultDisplay() [0x1ab418]:
                          │     │     FORCE_DESKTOP_FIRST || (isExtendedDisplayEnabled && hasExternalDisplay)
                          │     │     || (hasAnyTouchpadDevice() && hasAnyPhysicalKeyboardDevice())
                          │     │     || isDesktopFirstDeviceState
                          │     ├─ getTargetWindowingModeForDefaultDisplay() [0x1ab76c]:
                          │     │     true  → WINDOWING_MODE_FREEFORM   (5, 키보드/데스크톱 모드)
                          │     │     false → WINDOWING_MODE_FULLSCREEN (1, 터치/태블릿 모드)
                          │     └─ tabletModeChangeListener$1.onTabletModeChanged() [0x1ab384]:
                          │           접근성 활성 시 안내 토스트 이벤트 발행:
                          │           0x7f13051a ("Switched to tablet mode") / 0x7f130532 ("Switched to desktop mode")
                          ├─▶ NexusLauncherRelease.apk (classes.dex)
                          │     └─ DesktopFirstListener → isInDesktopFirstMode 갱신
                          │        (updateHotseatVisibilityForDesktopFirstMode / CHANGE_SHOW_DESKTOP_FIRST_TASKBAR)
                          └─▶ DesktopPowerService (desktop-services.jar!classes.dex)
                                ├─ handleTabletSwitchWakeup() [0x1399f8]:
                                │     TABLET 진입/해제 시 PowerManager.wakeUp(..., "TabletModeOn" / "TabletModeOff")
                                └─ DesktopInputDeviceController.shouldDeviceBeEnabled() [0x138e8c]:
                                      내장 키보드/터치패드는 state.hasProperty(102 /* OPEN */)일 때만 활성
                                      (키보드 장착 시 SW_TABLET_MODE=0 → OPEN(2) 전이로 즉시 활성화,
                                       외장 BT/USB 입력 장치는 isExternal()==true라 영향 없음)
```

- **오버레이 선행 조건 확인 (`FrameworkDesktopOverlay.apk`)**:
  - `config_isDesktopModeSupported = true`
  - `config_canInternalDisplayHostDesktops = true`
  - `config_enterDesktopByDefaultOnFreeformDisplay = true`
  - `DesktopServicesOverlay.apk`: `config_deviceStatePolicyProvider = "com.android.server.desktop.power.DesktopDeviceStatePolicy$Provider"`
- **추가 이점**:
  - 키보드가 분리된 터치 모드(`SW_TABLET_MODE=1`, `DEVICE_STATE_TABLET`)에서도 외부 디스플레이를 연결하거나 외장 풀 키보드+터치패드를 동시에 연결하면 `DesktopDisplayModeController`의 기존 조건(`isExtendedDisplayEnabled && hasExternalDisplay` / `hasAnyTouchpadDevice && hasAnyPhysicalKeyboardDevice`)에 따라 자동으로 데스크톱 우선 모드로 진입한다.
  - 반대로 포고 키보드를 탈착하면 `DesktopPowerService`가 화면을 자동으로 깨워 주며(`TabletModeOn`/`TabletModeOff`), `SystemUITitan`과 `NexusLauncher`가 디스플레이 0의 윈도잉 모드와 작업 표시줄/핫시트를 즉시 전환한다.

### 2.3 커널 드라이버 `lenovo_keyboard.ko` (`vendor_boot.img` ramdisk, 104,272 B)

| 항목 | 심볼 / 오프셋 | 정확한 동작 및 출력 포맷 | 파일 권한 / SELinux 라벨 |
| --- | --- | --- | --- |
| 연결 상태 | `kb_connect_status_show` (`0x3818`) | `sprintf(buf, "%d\n", status & 1)` → **`"1\n"`**(연결됨) / **`"0\n"`**(분리됨) | `0644`, `u:object_r:sysfs_kb:s0` |
| 홀 센서 GPIO | `kb_hall_status_show` (`0x3788`) | `gpiod_get_raw_value(plug_gpio)` → `"%d\n"` (**Active-Low**: `0`=자석 부착, `1`=분리) | `0644`, `u:object_r:sysfs_kb:s0` |
| 전체 상태 비트 | `keyboard_status_show` (`0x3000`) | `sprintf(buf, "status:0x%2x\n", status)` (`+0x600`) | `0644`, `u:object_r:sysfs_kb:s0` |
| 전원 상태 | `kb_power_status_show` (`0x37dc`) | `"%d\n"` | `0644`, `u:object_r:sysfs_kb:s0` |
| 장착 시퀀스 | `lenovo_kb_connect_work` (`0x1930`) | `lenovo_kb_keyboard_init()` → `lenovo_kb_touchpad_init()` → `status \|= 1` | `input_id = 0x19 / 0x17ef / 0x6271 / 0x10` |
| 탈착 시퀀스 | `lenovo_kb_hall_work` (`0x172c`) | `vdd_3p3_reg` 전원 차단 → `input_unregister_device(touchpad)` → `input_unregister_device(keyboard)` → `status &= ~1` | `EV_SW` 비트 없음 (`evbit`에 `EV_KEY/MSC/LED/REP`만 설정) |

- 드라이버 자체는 `kobject_uevent`를 직접 호출하지 않지만, `input_register_device()` / `input_unregister_device()`가 표준 Linux 입력 서브시스템 uevent(`ACTION=add|remove`, `SUBSYSTEM=input`, `PRODUCT=19/17ef/6271/10`)를 즉시 브로드캐스트한다.

---

## 3. 데몬 설계 (`gb_tablet_mode_bridge.c`)

파일: [patches/tb710fu/opt/tablet-mode/gb_tablet_mode_bridge.c](../patches/tb710fu/opt/tablet-mode/gb_tablet_mode_bridge.c)

- **제로 폴링**: 유휴 상태에서는 `poll(&pfd, 1, -1)`로 커널 `NETLINK_KOBJECT_UEVENT` 소켓에서 무기한 대기한다(CPU 깨움 0회).
- **초기화 순서(레이스 방지)**:
  1. `NETLINK_KOBJECT_UEVENT` 소켓을 먼저 바인딩(`SO_RCVBUF` 256 KiB, `CAP_NET_ADMIN` 불필요)해 부팅 중 핫플러그 엣지 유실을 방지한다.
  2. `/dev/uinput`을 열고(부팅 초반 `ueventd` 권한 적용 대기 최대 5초 백오프) `EV_SW` + `SW_TABLET_MODE` 전용 가상 입력 장치(`"Googlebook TB710FU Tablet Mode Bridge"`, `BUS_VIRTUAL`, `18d1:710f` — `17ef:6271`과 분리해 자가 매칭 방지)를 생성한다.
  3. `/sys/devices/platform/soc/soc:lenovo_kb/kb_connect_status`를 1회 읽어 초기 `SW_TABLET_MODE`를 발행한다(`"1\n"` → `0` 키보드 모드, `"0\n"` 또는 노드 미준비 → `1` 터치 모드). 커널 `input_dev->sw` 비트맵에 즉시 반영되므로 `InputFlinger`가 나중에 열어도 `EVIOCGSW`로 정확한 초기 상태를 읽는다.
- **탈착 시 50 ms 원샷 정착(settle) 타이머**:
  - `ACTION=add` (`SUBSYSTEM=input`, `PRODUCT=*/17ef/6271/*`) 수신 시 즉시 `SW_TABLET_MODE=0`을 발행한다.
  - `ACTION=remove` (`17ef:6271`) 수신 시 `lenovo_kb_hall_work`가 터치패드·키보드 2개를 모두 해제하고 `kb_connect_status` 비트 0을 클리어할 때까지 50 ms 원샷 `poll` 타임아웃 후 `kb_connect_status`를 1회 읽어 최종 상태를 확정한다. 부팅 시 키보드가 이미 장착되어 있다가 나중에 분리되는 경우에도 100% 레이스 없이 동작한다.
- **오버런/시그널 복구**: netlink `ENOBUFS` 또는 `SIGHUP` 수신 시 `kb_connect_status`를 재독출해 동기화하며, `SIGTERM`/`SIGINT` 시 `UI_DEV_DESTROY`로 깔끔하게 정리한다.

---

## 4. SELinux 정책 및 `neverallow` 검증 결과

### 4.1 R2 정책 감사 결과

| 대상 | R2 라벨 / 근거 | `neverallow` 감사 결과 |
| --- | --- | --- |
| `/dev/uinput` | `u:object_r:uhid_device:s0` (`plat_file_contexts:176`, `0660 uhid:uhid`) | **`plat_sepolicy.cil`에 `coredomain`의 `uhid_device` 접근을 막는 `neverallow` 없음.** 기존 `aoad`, `bluetooth`, `hal_bluetooth`, `shell`, `system_server`, `virtual_touchpad`와 동일 타입 |
| `/sys/devices/platform/soc/soc:lenovo_kb/` | `u:object_r:sysfs_kb:s0` (`vendor_sepolicy.cil:329`) | 전용 라벨(`sysfs_kb`)이므로 읽기 허용 시 **`neverallow` 위반 0건**. 상위 경로(`/sys/devices/platform/soc`)는 모두 표준 `sysfs` |
| 일반 `sysfs` 파일 | `u:object_r:sysfs:s0` | **주의**: `plat_sepolicy.cil:22244` (`coredomain.te:147`)에 `(neverallow base_typeattr_371 sysfs (file (ioctl read ... open ...)))` 존재! → 일반 `sysfs` 파일 읽기는 금지하고 **`sysfs (dir (search))` + `sysfs_kb (dir/file read)`만** 허용해 완벽 회피 |
| `netlink_kobject_uevent_socket` | `self` (`gb_tablet_mode_bridge`) | 비-앱 `coredomain`에 대한 차단 `neverallow` 없음 (`0`건) |

### 4.2 `secilc` 검증 결과 (Debian `secilc 3.8.1`, R2 전체 분할 정책)

> **참고**: Android 17 `plat_sepolicy.cil:11`의 `(policycap functionfs_seclabel)`은 호스트 Debian `secilc 3.8.1` 미지원 정책 캡이므로 오프라인 검증 시 해당 1줄만 제외한 사본을 사용했다(기기 내장 Android 17 `secilc`는 네이티브 지원).

| 검증 항목 | 실행 명령 | 결과 |
| --- | --- | --- |
| **R2 전체 런타임 컴파일** (`plat` + `mapping/34.0` + `system_ext` + `bridge.cil` + `product` + `vendor`) | `secilc -N -m -M true -G -c 33` | **PASS (`exit 0`, 1.6 MB 바이너리 정책 생성)** |
| **R2 전체 Strict `neverallow` 차분** (R2 원본 vs R2 + `bridge.cil`) | `secilc -m -M true -G -c 33` + `diff -u` | **PASS (`diff exit 0`, 신규 `neverallow` 위반 0건, `gb_tablet_mode_bridge` 언급 0건)** |
| **독립 Platform+Product Strict `neverallow`** (`plat` + `product` + `sysfs_kb` 스텁 + `bridge.cil`) | `secilc -m -M true -G -c 33` | **PASS (`exit 0`, `neverallow` 위반 0건)** |

---

## 5. 크로스 컴파일 검증 결과 (NDK r27b)

[patches/tb710fu/opt/tablet-mode/build.sh](../patches/tb710fu/opt/tablet-mode/build.sh)로 Android API 35 AArch64 PIE 바이너리를 빌드해 검증했다.

- 컴파일러: `$HOME/Library/Android/sdk/ndk/27.1.12297006/.../aarch64-linux-android35-clang`
- 플래그: `-std=c11 -O2 -Wall -Wextra -Werror -Wpedantic -fPIE -pie -fstack-protector-strong -D_FORTIFY_SOURCE=2 -Wl,-z,relro,-z,now,-z,noexecstack,-z,max-page-size=65536 -llog`
- 검증된 ELF 속성:
  - `ELF 64-bit LSB pie executable, ARM aarch64`, interpreter `/system/bin/linker64`, stripped
  - 모든 `PT_LOAD` 세그먼트 정렬 **`0x10000` (64 KB 페이지 정렬 충족)**
  - `FLAGS: BIND_NOW`, `FLAGS_1: NOW PIE`
  - 동적 의존성: `liblog.so`, `libdl.so`, `libc.so` (최소 의존성)
  - 빌드 출력 SHA-256: `dedd480afdc4183a52a5ed339cc2ae8662b7d9284552c55c3c5f3a0dc3ecacb2`

---

## 6. 배치 및 실기기 검증 절차

### 6.1 `system_ext` EROFS 배치 목록

1. 빌드된 바이너리 → `/system_ext/bin/gb_tablet_mode_bridge` (`0755 root:shell`)
2. [gb-tb710fu-tablet-mode-bridge.rc](../patches/tb710fu/opt/tablet-mode/gb-tb710fu-tablet-mode-bridge.rc) → `/system_ext/etc/init/gb-tb710fu-tablet-mode-bridge.rc` (`0644 root:root`)
3. [gb-tb710fu-tablet-mode-bridge.cil](../patches/tb710fu/opt/tablet-mode/gb-tb710fu-tablet-mode-bridge.cil) → `/system_ext/etc/selinux/system_ext_sepolicy.cil` 끝에 추가
4. [gb-tb710fu-tablet-mode-bridge.file_contexts](../patches/tb710fu/opt/tablet-mode/gb-tb710fu-tablet-mode-bridge.file_contexts) → `/system_ext/etc/selinux/system_ext_file_contexts` 끝에 추가

### 6.2 실기기 적용 후 검증 (`adb`, 비루트 `user` 빌드 가능)

```sh
# 1) 데몬 실행 상태 및 SELinux 도메인 확인 (u:r:gb_tablet_mode_bridge:s0, uid=uhid)
adb shell ps -AZ | grep gb_tablet_mode_bridge

# 2) 브리지 로그 및 AVC 거부 부재 확인
adb logcat -d -s gb_tablet_mode_bridge
adb logcat -d | grep -iE "avc:.*(gb_tablet_mode_bridge|uhid_device|sysfs_kb)"

# 3) 가상 SW_TABLET_MODE 입력 장치 등록 확인
adb shell dumpsys input | grep -A 8 "Googlebook TB710FU Tablet Mode Bridge"

# 4) 키보드 장착 ↔ 탈착 시 DeviceState 및 DesktopDisplayModeController 전환 확인
#    - 장착: DeviceState=2 (OPEN),   targetWindowingModeForDefaultDisplay=5 (FREEFORM),   Display#0 isDesktopFirst=true
#    - 탈착: DeviceState=3 (TABLET), targetWindowingModeForDefaultDisplay=1 (FULLSCREEN), Display#0 isDesktopFirst=false
adb shell dumpsys device_state | grep -E "Base state|Committed state|Current state"
adb shell dumpsys activity service com.android.systemui | grep -A 15 "DesktopDisplayModeController"
```
