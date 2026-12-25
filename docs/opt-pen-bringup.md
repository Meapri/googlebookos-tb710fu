# TB710FU Googlebook OS — Lenovo Tab Pen Pro 활성화 및 8192 필압/기울기 브링업 분석

대상 기기: 정발 12GB ROW Lenovo Yoga Tab (`TB710FU`) + **Lenovo Tab Pen Pro (`17ef:61a1`, 코드명 Parker)**  
기준 이미지: Googlebook OS Alpha 1 R2 (`CL3B.260622.276.R2`) · 순정 ZUI `17.5.04.059_260327_ROW`

## 1. 요약 (근본 원인)

실기기에서 펜을 화면에 대도 필기가 전혀 되지 않고 커널이 2초간 256회(정확히 128 Hz 스캔 주기) `[NVT-ts][D] nvt_check_stylus_state 1613: Enter stylus mode`를 찍으며 `NVTCapacitivePen`의 `ABS_PRESSURE` 최대값이 `4095`에 머무는 원인은 **두 가지가 겹친 상태**다.

1. **`nt36532_ts.ko`가 부팅 직후 펜 좌표 보고를 명시적으로 끈다.**
   - `nvt_ts_probe`(`.text+0x30d0–0x30ec`)는 `ts->support_pen = 0` (`+0x19b`), `ts->first_boot_flag = 1` (`+0x19c`), `ts->haptics = 0` (`+0x1a0`), `ts->pen_type = 0` (`+0x1a1`)로 초기화한 뒤, `Boot_Update_Firmware`를 **750 jiffies(약 3초) 지연 워크**로 예약한다(`.text+0x2d84`).
   - `Boot_Update_Firmware`(`.text+0x6b90–0x6bac`)는 `novatek_ts_fw.bin` 적재 직후 `ts->first_boot_flag == 1`을 확인하고 **`nvt_support_pen_set(0)` (펌웨어 명령 `{0x7b, 0x00}`)**을 전송한다.
   - 이 상태에서 펜을 화면에 대면 NT36532 펌웨어는 좌표 패킷(`point_data[66] == 0x01`)을 내보내지 않고, 대신 `point_data[1]>>3 == 0x1e, point_data[2] == 0x05, point_data[3] == 0x01` 패킷을 128 Hz로 올린다.
   - `nvt_ts_work_func`(`.text+0x3da8–0x3db8`)는 `nvt_check_stylus_state()`를 호출해 `Enter stylus mode` 로그와 `EV_KEY 249` 키 펄스만 `ts->input_dev`(손가락 터치 장치)에 주입한 뒤, 반환값이 `1`(non-zero)이므로 **즉시 반환(`b 0x3dbc`)하여 `NVTCapacitivePen` 좌표/필압/기울기 보고 경로(`.text+0x4324–0x4490`) 전체를 건너뛴다.**
2. **순정 ZUI에서 이 노드를 켜 주던 시스템 서비스가 Googlebook OS R2에 없다.**
   - 순정 ROW `059`의 `/system/framework/services.jar!classes3.dex` 안에 있는 `BluetoothPenConnectPolicy`와 `ZuiPenHapticPolicy`가 `TouchscreenServiceManager` → `vendor.lenovo.hardware.touchscreen.ITouchscreen/default` AIDL을 통해 `/proc/pen_type`, `/proc/support_pen`, `/proc/haptics`를 설정한다.
   - R2에는 벤더 HAL(`vendor.lenovo.hardware.touchscreen-service`)은 살아 있으나 호출 주체인 ZUI 서비스가 없어 세 노드가 모두 부팅 기본값 `0`에 고정된다.
   - 특히 `ABS_PRESSURE`를 `4095 → 8191`(8192단계)로 재등록하는 `nvt_pen_max_pressure_reconfig(1)`은 `/proc/pen_type`이 아니라 **`nvt_haptics_store` (`/proc/haptics`에 `1` 기록, `.text+0xa7e4`)**에서만 호출된다.

> [!NOTE]
> 실기기 로그의 `InputMethodManagerService: Delegator package does not match. Ignoring startStylusHandwriting` 경고(6회)는 AOSP 입력기의 스타일러스 필기 위임 패키지 불일치 검사 메시지이며, 커널이 펜 좌표 자체를 억제하는 128 Hz `Enter stylus mode` 루프의 원인이 아니다. 또한 무선 충전(`cps_wls_charger.ko`)과 자석 감지(`hall_detect.ko`)는 커널 내부 `hall_cps_list` notifier로 자율 동작하므로 이미 정상 작동(`LEVEL=100 ATTACHED=1 CHARGING_STATE=Charging TYPE=QI`) 중이다.

## 2. 역어셈블리 및 순정 ZUI 바이트코드 근거

### 2.1 `nt36532_ts.ko` procfs 인터페이스 (`nvt_extra_proc_init` 등)

`nvt_support_pen_store`, `nvt_pen_type_store`, `nvt_haptics_store`, `nvt_pen_wakeup_store`는 공통으로 유저 버퍼에서 **정확히 1바이트만 복사**(`__arch_copy_from_user(..., 1)`)한 뒤 `kstrtou8(buf, 16, &val)`로 16진수 파싱한다. 따라서 반드시 `"5"`, `"1"` 같은 단일 ASCII 16진 문자로 써야 한다(`"0x5"`나 앞 공백 불가).

| `/proc` 노드 | 핸들러 (오프셋) | 펌웨어 SPI 명령 (`0x50` 접두) | 드라이버 내부 동작 | 절전 복귀 시 자동 복원 (`nvt_restore_cmd_func`) |
| --- | --- | --- | --- | --- |
| `/proc/pen_type` | `nvt_pen_type_store` (`0xa908`) | `{0x7b, 0x04, val}` (3B) | `ts+0x1a1 = val` 저장 | 예 (`0x5274–0x5278`) |
| `/proc/support_pen` | `nvt_support_pen_store` (`0xa3f4`) | `{0x7b, val}` (2B, `val <= 3`) | `ts+0x19b = val` 저장 | 예 (`0x525c–0x5260`) |
| `/proc/haptics` | `nvt_haptics_store` (`0xa6ac`) | `{0x7c, val}` (2B, `val <= 1`) | `ts+0x1a0 = val` 저장 + **`nvt_pen_max_pressure_reconfig(val)` 호출** (`val==1` → `ABS_PRESSURE` max `8191`, 그 외 `4095`) | 예 (`0x5268–0x526c`) |
| `/proc/pen_wakeup_mode` | `nvt_pen_wakeup_store` (`0xab50`) | `{0x7d, val}` (2B, `val <= 1`) | `ts+0x1a2 = val` 저장 (화면 꺼짐 펜 깨우기) | 아니오 |
| `/proc/pen_wakeup_switch` | `msm_drm.ko`: `nvt_pen_wakeup_switch_store` (`0x147618`) | 없음 (`nvt_pen_wakeup_flag` 토글) | `1`이면 화면 꺼짐 시 터치/패널 전원 유지 | — |

### 2.2 `vendor.lenovo.hardware.touchscreen-service` AIDL 매핑

| AIDL 메서드 (`ITouchscreen` v3) | Transaction ID | 대상 `/proc` 노드 | 기록 값 |
| --- | ---: | --- | --- |
| `setPenMode(boolean)` (`0x3720`) | 11 | `proc/support_pen` | `true → 1`, `false → 0` |
| `setPenBle(boolean)` (`0x396c`) | 12 | `proc/support_pen` | `true(재연결 탐색) → 2`, `false(BLE 연결됨) → 3` |
| `ioctl(int cmd, String val)` (`0x39c0`) | 13 | `cmd=1`: `/proc/pen_wakeup_mode`<br>`cmd=3`: `/proc/pen_type`<br>`cmd=4`: `/proc/pen_wakeup_switch` | `cmd=1,4`: `"0"` / `"1"`<br>`cmd=3`: `"0"`–`"5"` |
| `setHaptics(int)` (`0x37c4`) | 14 | `proc/haptics` | `0` / `1` |

### 2.3 순정 ZUI `059` (`services.jar!classes3.dex` + `pen_config.xml`) 정확한 활성화 시퀀스

`BluetoothConstants` 및 `BluetoothPenConnectPolicy` / `ZuiPenHapticPolicy`에서 확인한 정식 값:

- `STYLUS_PEN_PARKER_INFO = "0x61A1:0x17EF:Lenovo Tab Pen Pro"`, `PEN_TYPE_PARKER = 2`, **`STYLUS_PARKER = "5"`**
- `BluetoothPenConnectPolicy.setConnectedPen` (`0x2834e8–0x283526`):
  - `penType == PEN_TYPE_PARKER (2)` → `writePenTypeCmdToTp("5")` → `ioctl(3, "5")` → **`/proc/pen_type = 5`**
  - `penType == PEN_TYPE_PICASSO (1)` (Tab Pen Plus `0x617F`) → `writePenTypeCmdToTp("2")` → **`/proc/pen_type = 2`**
- `BluetoothPenConnectPolicy.updateBluetoothConnectionStateChanged` (`0x283886–0x28389e`) 및 부팅 시 `initSystemProperties` (`0x282110–0x282112`):
  - `updateTpModeStatus(true)` → `setPenMode(true)` → **`/proc/support_pen = 1`**
  - *(참고: `setPenBle(false)`가 `/proc/support_pen`에 `3`을 추가로 쓰지만, `getPenMode()`는 `0`/`1`만 유효로 해석하고 `nvt_restore_cmd_func`는 화면 복귀 시 `ts->support_pen` 단일 값만 재전송하므로, 정적 부팅 활성화는 **`1`**이 안전하고 BLE 비연결 상태에서도 동작한다.)*
- `ZuiPenHapticPolicy.processParkerPenConnected` (`0x27cce6`) → `processHapticStatus(1)` → `setTpHapticStatus(1)` → **`/proc/haptics = 1`** (NT36532 `NVTCapacitivePen`을 `ABS_PRESSURE` 0–8191로 재등록)
- `pen_config.xml:55,67`: `pen_set_quick_create_screenoff_notes = 0`, `parker_quick_note = 0` → `/proc/pen_wakeup_mode`, `/proc/pen_wakeup_switch`는 순정 기본값 `0` 유지(깊은 절전 전력 소모 방지).

| 펜 모델 | BLE VID:PID | `/proc/pen_type` | `/proc/support_pen` | `/proc/haptics` | `ABS_PRESSURE` 범위 |
| --- | --- | :---: | :---: | :---: | :---: |
| **Lenovo Tab Pen Pro (Parker)** | `17ef:61a1` | **`5`** | **`1`** | **`1`** | **0–8191** |
| Lenovo Tab Pen Plus (Picasso) | `17ef:617f` | `2` | `1` | `0` | 0–4095 |

## 3. SELinux 정책 검증 결과

R2의 `plat_sepolicy.cil`, `mapping/34.0.cil`, `system_ext_sepolicy.cil`, `vendor_sepolicy.cil`을 직접 대조한 결과:

| 실행 주체 (`.rc` 위치) | 대상 라벨 | `open` | `write` | `dac_override` | 판정 |
| --- | --- | :---: | :---: | :---: | --- |
| `shell` (`adb shell`) | `u:object_r:proc:s0` | 불가 | 불가 | 불가 | 불가 (실기기 AVC와 일치). `hal_lenovotouchscreen_client`에도 `shell` 미포함(`vendor_sepolicy.cil:1131`) |
| `init` (`/system_ext/etc/init/`) | `u:object_r:proc:s0` | 가능 (`plat:44298`) | **불가** | 가능 (`plat:44042`) | **단독 `.rc` 실패 (`avc: denied { write }`)**. 반드시 전용 `genfscon` `.cil` 필요 |
| `vendor_init` (`/vendor/etc/init/`) | `u:object_r:proc:s0` | **가능** (`plat:78254,84873` `fs_type`) | **가능** (`vendor:7617` `proc_34_0`) | **가능** (`plat:78166`) | **SELinux 무변경으로 즉시 동작** |

> [!IMPORTANT]
> **부팅 타이밍 주의**: `nt36532_ts.ko`의 `Boot_Update_Firmware`가 `probe` 후 750 jiffies(~3초) 뒤에 `nvt_support_pen_set(0)`을 호출하므로, `on post-fs-data`나 `on boot`에서 기록하면 펌웨어 업데이트 직후 `0`으로 덮어씌워질 위험이 있다. 따라서 반드시 **`on property:sys.boot_completed=1`**에서 기록한다. 기록된 값은 드라이버 `ts` 구조체에 저장되어 이후 화면 끄기/켜기(suspend/resume)마다 `nvt_restore_cmd_func`가 자동 복원한다.

## 4. 패치 후보 비교 (택 1)

모든 후보 파일은 [`patches/tb710fu/opt/pen/`](../patches/tb710fu/opt/pen/README.md)에 준비했다.

### 안 A (권장 — `system_ext` EROFS 전용, `pack-custom-r2.sh` 파이프라인 친화적)

`scripts/pack-custom-r2.sh`는 이미 `system_ext` EROFS 편집을 지원하고 ext4 `vendor.img`는 건드리지 않는다. R2 `system_ext_sepolicy.cil:8192–8199`에 이미 배포·검증된 `gb_vm_compact_proc` (`patches/tb710fu/terminal-compact-policy.cil`) 패턴을 그대로 따른다.

1. [`gb-tb710fu-pen-enable.rc`](../patches/tb710fu/opt/pen/gb-tb710fu-pen-enable.rc) → `/system_ext/etc/init/gb-tb710fu-pen-enable.rc`
2. [`gb-tb710fu-pen-proc.cil`](../patches/tb710fu/opt/pen/gb-tb710fu-pen-proc.cil) → `/system_ext/etc/selinux/system_ext_sepolicy.cil` 끝에 추가
   - `/proc/{pen_type,support_pen,haptics}` 3개만 `gb_nvt_pen_proc`로 라벨링(`init`에 일반 `proc` 쓰기 권한을 열지 않음).
   - `fs_type`에 포함되므로 `vendor_init`의 기존 `chown`/`chmod`(`touchscreen-service.rc`)가 깨지지 않음.
   - `shell`에는 `ls -Z` 라벨 확인용 `getattr`만 허용(읽기·쓰기 금지).
3. *(선택)* [`gb-tb710fu-pen-proc-mapping-34.0.cil`](../patches/tb710fu/opt/pen/gb-tb710fu-pen-proc-mapping-34.0.cil) → `/system_ext/etc/selinux/mapping/34.0.cil` 끝에 추가 (`hal_lenovotouchscreen_default`의 기존 `proc_34_0` 접근 유지).

### 안 B (대안 — `vendor` ext4, SELinux 무변경)

`vendor.img`(ext4)를 편집할 수 있는 경우 SELinux `.cil` 수정 없이 단일 파일만 추가하면 된다.

1. [`vendor.lenovo.pen-enable.rc`](../patches/tb710fu/opt/pen/vendor.lenovo.pen-enable.rc) → `/vendor/etc/init/vendor.lenovo.pen-enable.rc`

## 5. 검증 명령

### 오프라인 정적 검증

```sh
python3 patches/tb710fu/opt/pen/verify.py
```

### 실기기 적용 후 검증 (`adb`, 비루트 `user` 빌드 가능)

1. **8192 필압 재등록 확인** (`/proc/haptics = 1` 성공의 직접 증거):
   ```sh
   adb shell getevent -pl | grep -A 35 "NVTCapacitivePen"
   ```
   - `ABS_PRESSURE`(`0018`)의 `max`가 **`8191`**로 바뀌었는지 확인한다(적용 전 `4095`).
   - `ABS_X` `0..20000`, `ABS_Y` `0..32000`, `ABS_TILT_X`/`ABS_TILT_Y` `-60..60`, `ABS_DISTANCE` `0..1` 유지 확인.

2. **실시간 좌표·필압·기울기·호버 이벤트 확인**:
   ```sh
   # eventN은 위 getevent -pl에서 NVTCapacitivePen으로 표시된 번호로 치환
   adb shell getevent -lt /dev/input/eventN
   ```
   - 호버 시 `BTN_TOOL_PEN DOWN`, `ABS_DISTANCE`, `ABS_X/Y` 출력 확인.
   - 필기 시 `BTN_TOUCH DOWN`, `ABS_PRESSURE`가 약→강→약으로 0–8191 범위에서 연속 변화하는지, 펜을 기울일 때 `ABS_TILT_X/Y` 부호와 크기가 변하는지 확인.

3. **SELinux 라벨(안 A) 및 AVC 거부 여부 확인**:
   ```sh
   # 안 A 적용 시 u:object_r:gb_nvt_pen_proc:s0 출력 확인
   adb shell ls -Z /proc/pen_type /proc/support_pen /proc/haptics

   # init / vendor_init 거부 기록이 없는지 확인
   adb shell logcat -d | grep -iE 'avc:.*(support_pen|pen_type|haptics|gb_nvt_pen_proc)'
   ```

4. **화면 끄기/절전 복귀 후 유지 확인**:
   - 전원 버튼으로 화면을 끄고 10초 뒤 켠 다음, 다시 필기하여 `nvt_restore_cmd_func`가 `pen_type=5`, `support_pen=1`, `haptics=1`을 자동 복원하는지 확인한다.
   - 커널 로그 확인이 가능한 환경이라면 `Enter stylus mode` 128 Hz 반복 로그가 사라지고 부팅 시 `Pen type state  5!`, `support pen state 1!`, `haptics state  1!` 3줄이 찍혔는지 대조한다.
