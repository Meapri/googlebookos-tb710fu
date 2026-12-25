# TB710FU Alpha 1 R2와 Lenovo ROW 출고 이미지 대조

2026-12-25 · 실물 수령 전 · 소스 및 저장소 문서와 구분해 **직접 읽은 이미지**를 기준으로 기록했다. 이 문서에서 ROW는 아래 7z 안의 순정 파일을, R2는 압축 배포본을 뜻한다. 실제 구매 기기의 출고 버전, 활성 슬롯, 주변기기 SKU, 업데이트 상태는 아직 모른다.

## 먼저 확인할 세 가지

1. **Phone Link의 출발점은 실행 중인 앱 버전이다.** 두 이미지 모두 `com.google.ambient.streaming`이 있지만 기본 APK에는 액티비티가 하나도 없다. R2 파일은 37,403바이트이고 기존 진단 도구가 찾는 `RemoteAppsLauncherActivity`를 선언하지 않는다. 설치 직후와 정상 업데이트 후, 실제 사용자의 패키지 경로·버전·구성요소부터 비교한다.
2. **Bluetooth에는 명시적인 기능 제한이 있다.** R2 제품 설정은 SBC를 제외한 여섯 코덱의 우선순위를 `-1`로 두고 LE Audio 프로필 여덟 개를 끈다. R2 앱 안에 우선순위와 절전 속성을 읽는 코드도 있다. 초기 페어링, 코덱 선택, 절전 후 재탐색을 독립적으로 재현해야 한다.
3. **키보드·펜은 하위 드라이버와 상위 동작의 증거가 갈린다.** ROW의 포고·노바텍·충전·홀 모듈 네 개는 R2 복구 램디스크에서도 바이트가 일치한다. R2에는 Lenovo 전용 키맵 11개, IDC 9개, ZUI 서비스와 앱이 빠졌다. 문자 입력·필압, 특수 키·펜 제스처, 자석 부착·실제 충전을 각각 따로 판정한다.

[검토용 패치와 적용 조건](../patches/tb710fu/peripherals/README.md) · [이미지 SHA-256](../patches/tb710fu/peripherals/evidence/images.tsv) · [주요 파일별 바이트 수와 SHA-256](../patches/tb710fu/peripherals/evidence/files.tsv) · [속성별 양쪽 원본 줄 번호와 값](../patches/tb710fu/peripherals/evidence/properties.tsv)

## 1. 실제로 대조한 범위

### 1.1 원본과 식별자

- ROW 원본은 `/Users/naen/Workspace/personal/tb710fu-assets/stock/TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327.7z`다. 7,631,565,787바이트이며 SHA-256은 `15eb3f960353991be91a1185cd0b51216c8d04941fe9d4be7b4a2c3483312a0c`다. 멤버의 공통 접두어는 `TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327/image/`다.
- R2 원본은 `/Users/naen/Workspace/personal/tb710fu-assets/releases/alpha1-r2-device/`다. `manifest.json`의 ID는 `googlebookos-tb710fu-alpha1-r2-device-20261021`, 소스 커밋은 `ced44f9a0af0f3fd9057476953ad5c09092543d9`다. `SHA256SUMS`에서 이미지 압축본 9/9개와 대조했다. `IMAGES_SHA256SUMS`에서 압축을 푼 `boot`, `init_boot`, `vendor_boot`, `vendor`, `system`, `system_ext`, `product` 7/7개가 일치했다. 두 vbmeta 파일은 압축본 확인 범위에만 포함했다.
- `super_1.img`의 12,288바이트 지점에서 LP 메타데이터 `0PLA`, 버전 10.2, 헤더 256바이트, 파티션 14개, 선형 extent 7개를 읽었다. A 슬롯은 각각 extent 1개, B 슬롯은 0개다. 512바이트 단위 길이가 서로 달라 `super_2.img`부터 `super_8.img`까지의 실제 크기와 일대일로 대응한다. 각 파일 내부 디렉터리도 대조했다. 실제 기기의 활성 슬롯은 이 기록으로 정해지지 않는다.

| ROW 멤버 | 파티션과 시작 섹터 | 비압축 바이트 | ROW 일반 파일 / 링크 | R2 일반 파일 / 링크 | 파일 시스템 ROW → R2 |
| --- | --- | ---: | ---: | ---: | --- |
| `super_2.img` | `odm_a` 2048 | 1,576,960 | 11 / 0 | 미배포 | ext4 |
| `super_3.img` | `product_a` 6144 | 3,248,455,680 | 593 / 0 | 614 / 0 | ext4 → EROFS |
| `super_4.img` | `system_a` 6350848 | 7,731,982,336 | 3,136 / 307 | 2,719 / 297 | ext4 → EROFS |
| `super_5.img` | `system_dlkm_a` 21452800 | 12,201,984 | 74 / 0 | 미배포 | ext4 |
| `super_6.img` | `system_ext_a` 21477376 | 645,853,184 | 1,204 / 2 | 1,055 / 2 | ext4 → EROFS |
| `super_7.img` | `vendor_a` 22738944 | 1,885,253,632 | 3,334 / 269 | 3,334 / 269 | ext4 → ext4 |
| `super_8.img` | `vendor_dlkm_a` 26421248 | 105,660,416 | 294 / 0 | 미배포 | ext4 |

**미배포**는 R2 묶음에 그 이미지가 없다는 뜻이다. `vendor_boot.img!/first_stage_ramdisk/fstab.qcom:38–44`에는 `odm`, `system_dlkm`, `vendor_dlkm` 마운트가 남는다. 이 보고서의 ROW 모듈·DTBO·BTFM·ODM 관련 판단은 같은 순정 버전을 유지한다는 조건이 붙는다. 도착한 기기의 실제 내용을 대신하지 않는다.

### 1.2 분석 방법과 한계

- `7zz` 26.06으로 필요한 멤버를 표준 출력으로 보냈다. 분리된 Linux 임시 볼륨에서 이미지 하나씩 `debugfs` 1.47.0의 `rdump`와 `fsck.erofs` 1.9.4의 `--extract`로 읽었다. 추출한 **일반 파일 전체의 상대 경로·크기·SHA-256**, 심볼릭 링크의 경로·대상을 비교했다. UID·모드·xattr 전체 동등성은 검사하지 않았다. 아래 권한 수치는 init·ueventd·SELinux 파일이 선언한 값이다.
- 공통 네 파티션의 직접 노출된 APK는 ROW 322개, R2 278개다. APEX 및 CAPEX 외피는 양쪽 42개씩이다. 해당 364개와 320개의 바이너리 AndroidManifest를 해석하고, Bluetooth 두 모듈과 R2 GMS APEX는 내부 파일 시스템까지 별도로 열었다. 나머지 APEX 안의 모든 파일, 다운로드 가능한 모듈, `/data`는 이 조사 범위 밖이다.
- XML 검사는 네 파티션의 `etc/{permissions,sysconfig,default-permissions}/*.xml`과 R2 GMS APEX의 두 XML에 대해 ROW 232개, R2 190개를 파싱했다. SKU 하위 디렉터리와 Bluetooth 모듈의 설정은 별도 확인했다. 매니페스트 요청, 허용 목록, 기본 부여 후보, 설치된 사용자의 실제 권한은 별개다.
- [파일 표](../patches/tb710fu/peripherals/evidence/files.tsv)는 전체 목록에서 선별한 282개 경로다. 재검사에서는 네 파티션과 ROW 전용 파티션의 카탈로그, 별도 추출한 램디스크·APEX의 바이트 및 내부 GMS 측정값을 대조했다. `vendor_boot.img!/`는 램디스크, `vendor_boot.img!dtb`는 연결된 DTB 원문, `/apex/`는 내부 경로다. `-`는 해당 입력의 해당 경로에 일반 파일이 없다는 뜻이다. 파일명이 달라진 경우와 R2 미배포 파티션도 포함한다. [속성 표](../patches/tb710fu/peripherals/evidence/properties.tsv)의 159행에서 동일 키는 파일별로 분리했고 중복 줄을 쉼표로 표시했다. 값이 있는 ROW 100행과 R2 152행의 줄 번호와 값을 해당 원문에 대조했다. 최종 `getprop`은 아직 측정하지 않았다.

## 2. 공통 기반과 지역 차이

### 2.1 부트 이미지, 모듈, vendor

- `boot.img`는 모두 Android 헤더 v4이고 커널은 35,428,864바이트다. 릴리스 문자열은 `6.1.128-android14-11-g5c2cea985a84-ab13606743`으로 같다. 커널 바이트의 SHA-256은 ROW `c15f065a81209c0e792f64805565a0817fc468d5c065c5cab15d48711ef87476`, R2 `d3c70cb5a569a83e3037721a584542e263b36f766a172911b2d152870df23384`다. 빈 헤더 명령줄에 R2가 `gb_vm_pool_mib=2048`을 넣었다. `init_boot.img`에는 서로 다른 `init`이 있고 R2에 `init.gb-original`이 더 있다.
- 내장 `IKCFG_ST` 설정은 양쪽 모두 `CONFIG_SUSPEND=y`, `CONFIG_PM_SLEEP=y`, `CONFIG_BT=m`, `CONFIG_BT_LE=y`, `CONFIG_INPUT_EVDEV=y`, `CONFIG_HID_MULTITOUCH=y`, `CONFIG_TYPEC_UCSI=y`, `CONFIG_TYPEC_DP_ALTMODE=y`다. 차이는 도구·헤더 검사 옵션, `CONFIG_UDMABUF=y`, 모듈 서명 키 경로다. 파일명이나 같은 릴리스 문자열로 실제 모듈 적재를 보장할 수 없다.
- `vendor_boot.img`의 v4 헤더에서 LZ4·CPIO 램디스크를 분리했다. 일반 파일 311개 중 310개와 `.ko` 304/304개가 동일하다. 차이는 `first_stage_ramdisk/fstab.qcom`의 세 파티션 EROFS 전환과 metadata·data의 `formattable` 제거다. `lib/modules/modules.load.recovery:185,213,255,256`의 네 장치는 일반 `modules.load` 목록에 없다.
- 정상 부팅 경로의 `/vendor/lib/modules`는 양쪽 모두 `/vendor_dlkm/lib/modules`를 가리킨다. ROW `vendor_dlkm`에서 모듈 285개, `system_dlkm`에서 60개를 확인했다. `/vendor/etc/init/hw/init.qti.kernel.rc:34–39,193,202,211`에서 `ro.vendor.qti.load_dlkm.service=native`면 `load_dlkm`를 시작하고, 빈 값이면 `gki.modprobe`와 `vendor.modprobe`를 사용한다. 후자의 `/vendor/bin/vendor_modprobe.sh:48–56`은 중복과 차단 목록을 거르고 나머지를 병렬 적재한다. `modules.load`의 순서는 초기화 완료 순서를 보장하지 않는다.
- `vendor.img`에서 일반 파일 **3,332/3,334개**와 링크 **269/269개**가 일치한다. R2 `/vendor/etc/init/hw/init.qcom.rc:741–746,762`에서 `qti-testscripts` 정의와 시작을, `init.qti.ufs.rc:28–29`에서 UFS 디버그 훅을 주석 처리했다. 양쪽의 vendor HAL·펌웨어·오디오 XML·정책 바이트는 같다.

### 2.2 ROW와 다른 DTB

`vendor_boot.img`에서 연결된 3,243,613바이트의 기본 DTB 6개를 길이 필드로 분할했다. 원문의 다른 바이트는 18개다. 0부터 센 오프셋 `200, 470502, 1069856, 1540162, 2057388, 2652748`마다 루트 `region_country` 값이 ROW의 `ROW`에서 R2의 `PRC`로 바뀐다. 다른 기본 DTB 노드 차이는 발견하지 못했다. [지역 소스 조각](../patches/tb710fu/peripherals/row/region-country.dtsi)을 각 R2의 디컴파일된 DTS 끝에 붙여 `dtc`로 다시 컴파일하면 같은 방법으로 재컴파일한 ROW DTB와 6/6개가 일치했다. 원본 이미지에 쓰지 않았다.

별도 `dtbo.img`는 ROW에만 있다. 0부터 센 35개 레코드에서 `novatek,pen-support`는 0·1·2·12–19의 11개, `cps,wls-charger-cps8601`과 `qcom,hall_detect`는 16–19의 4개에 나타난다. 예컨대 19번 DTS의 2717–2727, 2795, 2821행이다. **어느 오버레이가 실제 선택되는지가 미확인**이다. 부팅된 트리와 보드 변종을 먼저 읽고 지역 차이가 특정 동작에 영향을 주는지는 따로 검증한다.

## 3. 포고핀 키보드와 터치패드

### 3.1 배선부터 입력 이벤트까지

| 층 | 양쪽에서 확인한 근거 | 실기기에서 볼 것 |
| --- | --- | --- |
| 배선 | 첫 기본 DTB의 `/soc/lenovo_kb`, `compatible="lenovo,lenovo_keyboard"`, `uart-tx-gpios`·`uart-rx-gpios`·`plug-gpios`·`uart-wake-gpios`와 3.3V·1.8V 전원 | 붙였다 떼는 순간의 연결 상태와 두 입력 노드 생성·제거 |
| 모듈 | ROW `/vendor_dlkm/lib/modules/modules.load:76–77`의 `msm_geni_serial.ko`와 `lenovo_keyboard.ko`. `modules.dep:73,202`에서 직렬 드라이버가 키보드와 `panel_event_notifier.ko`에 의존 | `/proc/modules`, UART 드라이버 초기화, 장착 전후 `keyboard_status` |
| HAL | `/vendor/bin/hw/vendor.lenovo.hardware.keyboard-service`, `/vendor/lib64/liblenovo_keyboard.so`, `/vendor/etc/init/vendor.lenovo.hardware.keyboard.rc:1–11`의 `keyboard_hal_service`, `class hal`, 사용자·그룹 `system` | `vendor.lenovo.hardware.keyboard.IKeyboard/default`의 등록과 호출 클라이언트 |
| 권한 | 같은 RC와 `/vendor/etc/ueventd.rc:311`에서 `/dev/ttyHS1`을 `0660 system:system`으로 설정. RC에서 `/sys/devices/platform/soc/soc:lenovo_kb/keyboard_status`도 같은 설정 | `ls -lZ`와 실제 접근 거부. Bluetooth RC가 쓰는 UART는 `ttyHS0`다. |
| 서비스 정책 | `/vendor/etc/vintf/manifest/vendor.lenovo.hardware.keyboard.xml` v2, R2 `/system/etc/vintf/compatibility_matrix.device.xml:2032`, `/vendor/etc/selinux/vendor_service_contexts:5`, `vendor_file_contexts:820`, `vendor_sepolicy.cil:1104,4032–4055` | `hal_lenovokeyboard_client`의 명시적 구성원은 `system_server_34_0`이다. vendor HAL 등록과 프레임워크 호출을 따로 확인한다. |

모듈의 AArch64 코드를 해석했다. `lenovo_kb_keyboard_init`의 `.text+0x3a0c–0x3a2c`와 `lenovo_kb_touchpad_init`의 `0x4698–0x46c0`가 모두 버스 `0019`, VID `17ef`, PID `6271`, 버전 `0010`을 기록한다. 이름은 각각 `Lenovo Keyboard Pack For Yoga Tab Keyboard`와 `Lenovo Keyboard Pack For Yoga Tab Touchpad`다. **두 노드의 VID/PID가 같아서 같은 기기별 IDC가 선택될 수 있다.** 해당 조합을 전부 터치패드로 고정하는 수정은 일반 키 입력에도 영향을 줄 수 있다.

`custom_key_map`은 `.rodata+0x410`의 128바이트, 16쌍이다. `lenovo_kb_cuskey_report`의 `.text+0x3ee8–0x3f08`에서 `input_event`에 `EV_MSC / MSC_SCAN`을 전달한 뒤 `EV_KEY / KEY_UNKNOWN` 240을 보낸다. 상수명은 R2 `kernel-source.tar.gz`의 `kernel/include/uapi/linux/input-event-codes.h`와 대조했다. `getevent`의 키 번호 240 하나만 저장하면 서로 다른 버튼을 구분하기 어렵다.

### 3.2 실제로 사라진 상위 구성

두 vendor 모두 `/vendor/usr`가 없고 그 아래 `idc`·`keylayout`·`keychars` 파일도 없다. 차이는 `/system/usr`에 있다.

| 디렉터리 | ROW → R2 | ROW에만 / R2에만 / 같은 이름·다른 바이트 |
| --- | ---: | ---: |
| `idc` | 33 → 22 | 12 / 1 / 0 |
| `keylayout` | 189 → 188 | 12 / 11 / 7 |
| `keychars` | 4 → 4 | 0 / 0 / 0 |

ROW의 `Vendor_17ef_*` 파일은 IDC 9개와 KL 11개이며 R2에서 모두 사라졌다. 네 KCM은 `Generic.kcm`, `Virtual.kcm`, `Vendor_18d1_Product_0200.kcm`, `Vendor_18d1_Product_5018.kcm`으로 바이트까지 동일하다. 전용 KCM을 새로 만들 근거는 없다. [빠진 파일별 처리표](../patches/tb710fu/peripherals/evidence/held.tsv)에 대상 외 ID와 `gpio-keys.kl`도 기록했다. [원본 검토 절차](../patches/tb710fu/peripherals/README.md)로 순정 전용 파일 32개 각각의 차이를 생성해 원래 파일 바이트와 대조했다.

- ROW `/system/usr/idc/Vendor_17ef_Product_6271.idc`는 `device.internal = 0`과 `device.lenovo_type = touchpad`를 선언한다. 두 번째 키는 ROW `/system/lib64/libinputreader.so`에 문자열이 있고 조사한 R2 입력 라이브러리에서는 찾지 못했다. 초안에는 첫 줄만 남겼다.
- ROW `/system/usr/keylayout/Vendor_17ef_Product_6271.kl:448–455`의 사용량 코드는 모두 모듈 테이블에 있다. 코드 `0x0c0390`과 `0x0c0393`도 모듈에서 발견했지만 이 KL의 대응 행이 없어 비워 뒀다.

| 사용량 코드 | ROW 키 이름 | R2 후보와 남은 확인 |
| --- | --- | --- |
| `0x0c038e` | `SCREEN_LOCK` | `LOCK`. 잠금과 화면 꺼짐을 구분한다. |
| `0x0c0391` | `MUTE` | `MUTE`. 마이크 상태와 LED를 함께 확인한다. |
| `0x0c0392` | `TP_MUTE` | 보류. 아래 ROW XML도 터치패드 전환 지원을 끈다. |
| `0x0c0394` | `FULL_SCREEN` | `FULLSCREEN`. 앱별 동작을 확인한다. |
| `0x0c0395`, `0x0c0397` | `SPLIT_SCREEN`, `SUPER_CONNECT` | ZUI 처리 주체가 없어 보류한다. |
| `0x0c0398`, `0x0c0399` | `APP1`, `APP2` | 앱 지정 정책과 처리 주체가 필요하다. |

ROW의 스캔 코드 113은 `LENOVO_VOLUME_MUTE`, 152는 `POWER`다. R2 `Generic.kl`은 각각 `VOLUME_MUTE`와 `LOCK`이다. 654·655의 `KEYBOARD_RESTORE`·`KEYBOARD_REVERSE`와 여러 ZUI 전용 라벨은 R2 입력 라이브러리에서 찾지 못했다. 공용 레이아웃과 전원 키는 그대로 두었다. `gpio-keys.kl`의 102 `HOME`, 766 `CAMERA`도 별도 노드의 실제 이벤트를 확인해야 한다.

ROW `/system/usr/kb-type-config/lenovo_keyboard.xml:7–16,27,40–45`는 `17ef:6271`의 ROW 상품명을 `Lenovo Yoga Tab Keyboard`로 지정하며 `support_touchpad_toggle=false`, `support_backlight=false`다. 터치패드 자체가 없다는 의미로 읽으면 안 된다. ROW `/system/framework/framework.jar!classes4.dex`와 `services.jar!classes3.dex`에서 `vendor/lenovo/hardware/keyboard/IKeyboard` 참조를 찾았다. R2 대응 DEX에서 이 참조를 찾지 못했다. ROW `/system/app/ZuiKeyboardUpdate/ZuiKeyboardUpdate.apk`의 `com.zui.keyboardupdate` `V_20250819`(2)와 `/system/app/ZuiKeyboardUpdateOlympia/ZuiKeyboardUpdateOlympia.apk`의 `com.zui.keyboardupdate.olympia` `V...251003`(2)도 R2에 없다. 어느 앱이 구매한 키보드의 업데이트를 담당하는지는 미확인이다.

## 4. Lenovo Tab Pen Pro

### 4.1 디지타이저, 배터리, 홀 센서

- `/vendor_dlkm/lib/modules/modules.load:105,147–148`에서 `nt36532_ts.ko`, `cps_wls_charger.ko`, `hall_detect.ko`를 확인했다. `modules.dep:264`에서 터치 드라이버는 `panel_event_notifier.ko`와 `facsysfs.ko`, 184행에서 홀 드라이버는 충전 드라이버에 의존한다. 세 파일과 위 키보드 모듈은 ROW DLKM, ROW·R2 vendor 램디스크의 동일 이름 파일이 각각 같은 SHA-256이다.
- `nt36532_ts.ko`의 `novatek,NVT-ts-spi`, `NVTCapacitiveTouchScreen`, `NVTCapacitivePen`, `input/pen`, `novatek_ts_fw.bin`, `novatek_ts_mp.bin` 문자열을 확인했다. 양쪽 `/vendor/firmware/novatek_ts_fw.bin`과 `novatek_ts_mp.bin`은 각각 245,760바이트로 대응 원본끼리 일치한다.
- `nvt_pen_input_config`의 `.text+0x2300–0x241c`에서 `input_set_abs_params` 여섯 호출에 전달하는 인자는 아래와 같다. `0x245c–0x2464`에서는 버스 필드에 `0x1c`를 설정한다. 기준 헤더는 위 커널 소스의 `input.h`와 `input-event-codes.h`다.

| 축 | 모듈에 기록된 최소–최대 | 실물 판정 |
| --- | --- | --- |
| `ABS_X`, `ABS_Y` | 0–20000, 0–32000 | 모서리 정확도와 회전 |
| `ABS_PRESSURE` | 0–4095 | 실제로 여러 값이 증가·감소하고 앱에 전달되는지 |
| `ABS_DISTANCE` | 0–1 | 호버와 접촉을 구분하는지 |
| `ABS_TILT_X`, `ABS_TILT_Y` | 각각 −60–60 | 기울기에 따라 두 축의 부호가 바뀌는지 |

모듈이 선언한 범위에서 필압의 유효 단계 수나 샘플링 속도를 추정하지 않았다. 이 SPI 입력과 `17ef:61a1` 블루투스 버튼 경로의 실제 연결 관계도 미확인이다.

- 양쪽 `/vendor/etc/init/vendor.lenovo.hardware.touchscreen-service.rc:7–12,20–30`에서 `/proc/{support_pen,Pen_ID,pen_type,pen_wakeup_mode,pen_wakeup_switch,haptics}`에 `system:system 0660`을 지정한다. `touchscreen_hal_service`는 `/vendor/bin/hw/vendor.lenovo.hardware.touchscreen-service`를 실행한다. `/vendor/etc/vintf/manifest/vendor.lenovo.hardware.touchscreen-service.xml`은 `ITouchscreen/default` v3, R2 프레임워크의 `compatibility_matrix.device.xml:2113`도 v3을 명시한다. `vendor_service_contexts:8`과 `vendor_sepolicy.cil:1131,4127–4145`에 서비스·클라이언트·proc 규칙이 남아 있다.
- `cps_wls_charger.ko`에서 `hall_cps_notify`, `pen_batt_level`, `pen_power_status`, `pen_bluetooth_mac`을 확인했다. `/vendor/etc/selinux/vendor_file_contexts:746–750`는 `/sys/devices/platform/soc/9c0000.qcom,qupv3_i2c_geni_se/98c000.i2c/i2c-2/2-0041/` 아래 두 `pen_farOrnear` 노드와 배터리·전원·주소 노드를 `vendor_sysfs_factory`로 지정한다. 실제 장치 생성 여부는 별도다. 주소는 수집하지 않는다.
- 양쪽 `/vendor/etc/init/vendor.lenovo.hardware.battery-service.rc`의 `battery_aidl_service`, `/vendor/bin/hw/vendor.lenovo.hardware.battery-service`, VINTF의 `IBattery/default` v5, 바이너리의 `wls_tx/cmd`와 `wls_tx_bot/cmd` 문자열을 확인했다. Hall·펜 충전 전용이라는 이름의 독립 데몬은 vendor 실행 파일과 init 목록에서 찾지 못했다. 이 문자열만으로 펜 충전 담당 경로를 확정할 수 없다.

### 4.2 필기와 별개로 빠진 기능

`/vendor/build.prop:32–35`는 양쪽 모두 `ro.vendor.config.lgsi.pen.bluetooth_key.support=1`, `ro.vendor.config.lgsi.pen.event.name=touch-pen`, `ro.vendor.config.lgsi.pen_info=0x61A1:0x17EF:Lenovo Tab Pen Pro;0x617F:0x17EF:Lenovo Tab Pen Plus`다. 46행의 `ro.vendor.config.lgsi.btpen.name.row`는 Plus다. 이름 문자열 하나로 Pro를 판정하지 않는다.

| ROW에서 확인하고 R2에서 찾지 못한 항목 | 범위와 조치 |
| --- | --- |
| `/system/usr/idc/Vendor_17ef_Product_61A1.idc` | `touch.orientationAware=1`과 `touch.deviceType=touchScreen`. R2 `/system/lib64/libinput.so`의 파일명 포맷은 `Vendor_%04x_Product_%04x%s`다. 초안은 소문자 `61a1`로 만들고 좌표 노드 확인 전에는 보류한다. |
| `/system/usr/keylayout/Vendor_17ef_Product_61a1.kl:1–6` | `0x0c0601` 두 번 클릭, `0x0c0610` 세 번 클릭, `0611` 길게 누름, `0612` 아래, `0613` 위, `0614` 클릭. `PEN_TWO_CLICK`·`PEN_360_THREE_CLICK`·`PEN_D_*` 라벨에 대응하는 R2 ZUI 키 처리를 확인하지 못했다. |
| `/system/priv-app/PenService/PenService.apk`, `/system/app/ZuiPenGen/ZuiPenGen.apk` | `com.lenovo.penservice` `1.8.220251113`(1802), `com.zui.pengen` `1.0.0.0.0413`(10000413). |
| `/system/etc/pen/pen_config.xml:50,67,81` | `parker-v1`은 Lenovo Tab Pen Pro다. `parker_quick_note`는 기능 1, 기본 설정 0이다. 펜 자체의 펌웨어 업데이트 가능 여부는 판정할 수 없다. |
| `/system/etc/permissions/privapp-permissions-lenovoime.xml` | 파일명과 달리 `com.lenovo.penservice` 블록에 19개 항목이 있다. `privapp-permissions-com.zui.pengen.xml`, `/system/etc/sysconfig/initial-stopped-states-com.lenovo.penservice.xml`, `/system/etc/motorola/bgintents/com.lenovo.penservice.bgintents.xml`도 ROW 전용이다. 클라이언트가 없고 일부는 강한 권한이므로 복원 보류다. |
| `/system/framework/framework-res.apk` | ROW의 스타일러스 패키지 배열 `config_stylus_pen_haptic_packages` 92개, `bigpalm` 106개, `boost` 26개, `game` 28개, 우선 처리 4개가 R2에서 빠졌다. `config_enableStylusPointerIcon=true`는 공통이다. |
| `/system/build.prop:287` | ROW `ro.surface_flinger.set_pen_timer_ms=10000`과 같은 키가 ROW `/system/bin/surfaceflinger`에 있다. R2의 속성 파일과 SurfaceFlinger 실행 파일에서 같은 문자열을 찾지 못했다. 속성만 옮겼을 때 효과는 불명이다. |

ROW의 `Vendor_beef_Product_dead.idc`에는 ZUI stylus 주석이 있지만 해당 VID/PID가 Novatek 펜이라는 근거는 없다. 양쪽 권한 XML에서 `android.hardware.stylus`를 명시한 기능 선언은 찾지 못했다. 양쪽 모두 `/vendor/etc/permissions/android.hardware.touchscreen.multitouch.jazzhand.xml`이 있고 터치 관련 기능이 선언돼 있다. 확인하지 않은 펜 기능을 시스템에 광고하는 변경은 제외했다.

## 5. Bluetooth 페어링과 오디오

### 5.1 공통 하드웨어 경로

- `/vendor/etc/vintf/manifest_pineapple.xml`과 `manifest_cliffs.xml`은 `target-level="8"`이다. `android.hardware.bluetooth@1.1::IBluetoothHci/default`, 오디오 `@7.1::IDevicesFactory/default`, 효과 `@7.0::IEffectsFactory/default`, QTI `@2.1::IBluetoothAudioProvidersFactory/default`를 확인했다. 별도 `/vendor/etc/vintf/manifest/bluetooth_audio.xml`은 AIDL v3 `IBluetoothAudioProviderFactory/default`다. R2 `/system/etc/vintf/compatibility_matrix.8.xml:136–157`에는 HIDL 1.0–1, AIDL HCI, 오디오 v3 항목이 있다. 이 대조만으로 전체 VINTF 검증을 통과한 것은 아니다.
- `/vendor/etc/init/android.hardware.bluetooth@1.1-service-qti.rc:1–9`는 `vendor.bluetooth-1-1-qti`를 `/vendor/bin/hw/android.hardware.bluetooth@1.1-service-qti`로 실행한다. 사용자 `bluetooth`, `ttyHS0` 관련 설정이다. R2 `/system_ext/etc/init/gb-hidl-client-compat.rc`는 조기 부팅 시 `hwservicemanager.always_sets_disabled=false`를 설정한다. R2 Bluetooth JNI에도 HIDL 인터페이스 문자열이 있다. 실제 선택된 전송 경로와 등록 여부는 실물에서 확인한다.
- ROW `/system_dlkm/lib/modules/6.1.128-android14-11-g5c2cea985a84-ab13606743/modules.load:31–34,40–42`에 `hci_uart`, `btqca`, `bluetooth`, `rfcomm`, `hidp` 등이 있다. ROW `/vendor_dlkm/lib/modules/modules.load:286,289`에 `btpower.ko`·`btfmcodec.ko`가 있다. `vendor_boot.img!/first_stage_ramdisk/fstab.qcom:60`에서 `/dev/block/bootdevice/by-name/bluetooth`를 `/vendor/bt_firmware`에 VFAT로 마운트한다. ROW `BTFM.bin` 내부 `/image/hmtbtfw20.ver`는 `BTFW.HAMILTON.2.0.1-00442-PATCHZ-1`이다. 어느 패치를 장치가 선택했는지는 미확인이다.
- `/vendor/etc/selinux/vendor_sepolicy.cil:3183–3187,5074–5082`에 Bluetooth 장치·소켓·펌웨어 읽기 규칙이 있다. R2 `/system/etc/selinux/plat_sepolicy.cil:19488,19548,25459`에는 오프로드·일반 Bluetooth 속성 및 `bluetooth_config_prop` 읽기 규칙이 있다. `plat_property_contexts:37,678–683,693,707`에서 접두어, 코덱 우선순위, 명령 번호, HID 깨우기 라벨을 확인했다. 새 포괄 허용 규칙을 제안하지 않는다.

### 5.2 앱, 오디오 정책, LE 설정

| 항목 | ROW | R2 |
| --- | --- | --- |
| APEX 외피 | `/system/apex/com.android.bt.apex`, 코드 360499999 | `/system/apex/com.google.android.bt.apex`, 코드 371899999 |
| `/apex/com.android.bt/app/` 아래 | `Bluetooth@BP2A.250605.031.A3/Bluetooth.apk`, `com.android.bluetooth` 16(36) | `BluetoothGoogle@CL3B.260622.276.R2/BluetoothGoogle.apk`, `com.google.android.bluetooth` 17(37) |
| `etc/bluetooth/le_audio/audio_set_configurations.json` | 조합 226, 코덱 114, QoS 34 | 조합 216, 코덱 120, QoS 27 |
| `audio_set_scenarios.json` | 시나리오 5 | 시나리오 5 |
| `etc/bluetooth/` | `bt_stack.conf`, `interop_database.conf`, `bt_did.conf`, `cs_configs.xml` | 앞의 두 파일이 있고 뒤의 두 이름은 없다. |

양쪽의 `/vendor/etc/audio_policy_configuration.xml`, `a2dp_audio_policy_configuration.xml`, `bluetooth_qti_audio_policy_configuration.xml`, `bluetooth_qti_hearing_aid_audio_policy_configuration.xml`, `usb_audio_policy_configuration.xml`과 `/vendor/etc/audio/sku_{pineapple,pineapple_qssi,cliffs,cliffs_qssi}/audio_policy_configuration.xml`은 각각 일치한다. `sku_pineapple`의 313–338행에 A2DP·헤드폰·스피커와 BLE 헤드셋·스피커·브로드캐스트 출력이 있다. `/vendor/lib64/hw/android.hardware.bluetooth.audio-impl-qti.so`와 `/vendor/lib64/btaudio_offload_if.so`도 같다. `/vendor/build.prop:243–246,276,321`의 오프로드 능력 목록에는 SBC·AAC·aptX·aptX HD·LDAC가 들어간다. 목록과 연결 협상 결과는 따로 기록한다.

### 5.3 R2의 구체적 제한과 분리 실험

| 근거 | 관찰 및 검증 순서 |
| --- | --- |
| `/product/etc/build.prop:141–149` | 주석이 `Disable all A2DP codecs but SBC`다. `bluetooth.a2dp.source.{aac,aptx,aptx_hd,ldac,opus,lhdcv5}_priority.config=-1` 여섯 줄이 있다. 같은 수신기의 순정 협상 결과와 먼저 비교한다. |
| `/product/etc/build.prop:75–82`와 `/vendor/build.prop:330–337,348–355` | `bluetooth.profile.*.enabled` 중 BAP 방송 보조·방송 소스·유니캐스트 클라이언트, CCP 서버, HAP 클라이언트, CSIP 코디네이터, VCP 컨트롤러, MCP 서버가 각각 제품 `false`, vendor `true`다. |
| `/product/etc/build.prop:70–74,83–84,94–96`와 `/system_ext/etc/build.prop:37–42` | `ro.bluetooth.leaudio_offload.supported`는 제품 `false`와 확장 `true`, `persist.bluetooth.leaudio_offload.disabled`는 제품 `true`와 확장 `false`가 공존한다. `persist.bluetooth.leaudio.toggle_visible=false`와 `bluetooth.leaudio.toggle_visible=true`는 다른 키다. 기본 연결과 스위처, 목록 우회, 코덱 확장도 별도 항목이다. |
| `/product/etc/build.prop:151–156`, `/system/build.prop:156` | `bluetooth.power.suspend.{disconnect_acl,scan_mode_none,stop_le_scan,pause_advertisement}.enabled=true`, `bluetooth.core.acl.wakelock_timeout=5000`, `bluetooth.power.suspend.hid_wake_up.enabled=true`가 있다. 절전 복귀 시 ACL 재연결, HID 깨우기, BLE 탐색, 광고 재개를 분리한다. |
| `/product/etc/build.prop:158–162` | `bluetooth.core.le.use_msft_hci_ext=true`, 주석 `Intel=0xFC1E`, `bluetooth.hci.msft_vendor_opcode=64542`가 있다. R2 `libbluetooth_jni.so`에는 명령 번호 키가 있지만 조사한 R2 파일에서 첫 번째 키의 참조를 찾지 못했다. 실제 명령 전송이나 실패를 입증하지 않는다. |
| `/product/etc/build.prop:210–221` | A2DP source, AVRCP, HFP AG, GATT, HID host 등은 활성 값이다. ROW의 HID device 역할은 `true`, R2는 `false`다. 외부 키보드를 받는 host 역할과 구별한다. |

**코드에서 재확인했다.** R2 `BluetoothGoogle.apk!classes.dex`를 `dexdump -d`로 읽었다. `com.android.bluetooth.a2dp.A2dpCodecConfig.assignCodecConfigPriorities`는 예를 들어 DEX 명령 오프셋 `0x23–0x2e`의 AAC와 `0x5f–0x6a`의 LDAC에서 리소스 정수를 기본값으로 `SystemProperties.getInt`를 호출한다. `aapt2 dump resources`로 읽은 R2 기본 우선순위는 SBC 1001, AAC 2001, aptX 3001, aptX HD 4001, LDAC 5001, Opus 1501이다. [A2DP 초안](../patches/tb710fu/peripherals/bluetooth/a2dp.patch)은 공통 vendor 능력 목록에 있는 네 코덱(AAC·aptX·aptX HD·LDAC)의 제품 설정만 제거한다. 실제 지원 코덱, 라이선스, 선택된 경로는 아직 모른다.

같은 DEX의 `com.android.bluetooth.btservice.AdapterService.init`은 `0x112–0x133`에서 절전 속성 네 개를 `getBoolean`으로 읽고 하나라도 참이면 `AdapterSuspend`를 생성한다. `AdapterSuspend.handleSuspend`의 `0x75`와 `0x7c`에는 `disconnectProfiles` 및 `disconnectAllAcls` 호출 경로가 있다. 기능이 언제 실행되는지, 기기가 깊은 절전에 들어가는지, 복귀 시 링크가 살아나는지는 실측이 필요하다. [Bluetooth 문자열 위치표](../patches/tb710fu/peripherals/evidence/bt-consumers.tsv)는 두 APEX의 APK·JAR DEX, 네이티브 라이브러리, 시스템 `framework.jar`·`services.jar`에서 키 뒤에 NUL이 오는 문자열을 검색한 결과다. 문자열 존재만으로 실행을 단정하지 않는다.

ROW `/system/build.prop:129`에 `ro.bluetooth.library_name=libbluetooth_qti.so`가 있지만 공통 네 파티션의 직접 노출된 파일에서 그 이름을 양쪽 모두 찾지 못했다. R2에 과거 라이브러리명을 강제로 넣지 않는다. 다른 버전의 `bt_did.conf`·`cs_configs.xml`, 일반 오디오 지연·오프로드 속성도 사용 주체를 먼저 확인한다.

## 6. USB-C DisplayPort와 깊은 절전

### 6.1 영상과 소리를 별도로 추적

1. **포트와 케이블** — 양쪽 `/vendor/etc/vintf/manifest/android.hardware.usb-service.qti.xml`과 `android.hardware.usb.gadget-service.qti.xml`에서 `IUsb/default` 및 `IUsbGadget/default` AIDL v1을 확인했다. `/vendor/etc/init/android.hardware.usb-service.qti.rc`는 `vendor.usb-hal`을 `system` 사용자와 `system mtp usb` 그룹으로 실행한다. `vendor.lenovo.hardware.usb.rc`의 `usb_hal_service`와 Lenovo USB v1도 있다. `/vendor/etc/ueventd.rc:477–480`은 `/sys/class/typec/port0`의 `data_role`·`power_role`·`port_type`을 `0660 system:usb`, `port0-partner/accessory_mode`를 `0440 system:usb`로 지정한다.
2. **대체 모드와 DRM** — ROW `/vendor_dlkm/lib/modules/modules.load:33,36,80,100,103,397,403`에 `pmic_glink.ko`, `altmode-glink.ko`, `drm_dp_aux_bus.ko`, `ucsi_glink.ko`, `redriver.ko`, `msm_drm.ko`, `msm_ext_display.ko`가 있다. `modules.dep:71,126,207`에서 Alt Mode와 UCSI가 PMIC GLINK에, DRM이 Alt Mode와 터치 모듈 등에 의존한다. ROW DTBO 19번 `/fragment@37/__overlay__/qcom,dp_display@ae154000`의 첫 `reg`는 `0xaf54000`이고 `qcom,altmode-dev`·`usb-phy`가 있다. 노드 이름의 숫자만 보고 RC 경로가 틀렸다고 판단하면 안 된다.
3. **디스플레이 HAL** — `/vendor/etc/vintf/manifest/vendor.qti.hardware.display.composer-service.xml`은 `android.hardware.graphics.composer3` v2 및 `vendor.qti.hardware.display.config` v11을 선언한다. Lenovo display v3과 `/vendor/etc/init/vendor.lenovo.hardware.display-service.rc`의 `display_aidl_service`도 공통이다. 해당 RC 3–5, 10–12행은 `/sys/devices/platform/soc/af54000.qcom,dp_display/{prefer_mode,hpd_sim,mode_index}`에 `system:system 0666`을 선언한다. `vendor_sepolicy.cil:3970–3985,5734–5739`에는 그래픽·USB PD sysfs 규칙이 있다. 이 감사에서 노드에 쓴 값은 없다. HPD를 모의 생성하지 않는다.
4. **DisplayManager·오디오** — 양쪽 `/vendor/etc/displayconfig/display_id_4630947039571902851.xml`과 `/system/etc/displayconfig/default_television.xml`은 각각 바이트가 같다. `framework-res.apk`에는 양쪽 모두 `config_supportsMultiDisplay=true`, `config_externalDisplayPeakWidth/Height/RefreshRate=0`이 있다. R2 기본 `config_appExternalDisplayBaseModeRefreshRateVoteEnabled=true`를 `/product/overlay/FrameworkDesktopOverlay.apk`가 `false`로 정의한다. R2 기본 `config_deprioritizeHdmiAudioDefault=true`도 확인했다. `sku_pineapple/audio_policy_configuration.xml:297,427`에 HDMI `AUDIO_DEVICE_OUT_AUX_DIGITAL`과 경로가 있다. 실제 활성 RRO와 EDID, 화면 모드, 소리 출력 대상은 실측해야 한다.

직접 연결한 DP 케이블과 PD 허브를 각각 시험한다. Type-C 파트너 → DRM 연결·모드 → Android 디스플레이 ID → 오디오 출력 순으로 처음 끊기는 지점을 찾는다. 이번 대조에서 유실된 전용 DP HAL·XML을 특정하지 못해 별도 출력 모드를 강제하는 패치를 만들지 않았다.

### 6.2 절전과 복귀

- 양쪽 `/vendor/etc/vintf/manifest/power.xml`의 `IPower/default` v4, `/vendor/etc/init/android.hardware.power-service.rc`의 `vendor.power`, `/vendor/bin/hw/android.hardware.power-service`와 `/vendor/etc/powerhint.xml`은 동일하다.
- `/system/bin/hw/android.system.suspend-service`는 ROW 205,088바이트, R2 170,224바이트다. `/system/etc/vintf/manifest/android.system.suspend-service.xml`에서 양쪽 모두 AIDL `ISystemSuspend/default`를 선언한다. ROW에만 `max-level="6"` HIDL 1.0 선언도 있다. 두 vendor의 목표 레벨은 8이다.
- `/system/etc/init/android.system.suspend-service.rc`는 `system_suspend`를 `early_hal`, `system`, `system wakelock`, `BLOCK_SUSPEND`로 정의한다. `/system/etc/init/hw/init.rc:444–446`에서 `/sys/power/state`와 `wakeup_count` 소유자를 `system:system`으로 바꾸고 `state`를 `0660`으로 설정한다. R2의 `/sys/module/suspend/parameters/pm_fs_abort` 소유자 변경은 `ro.board.api_level=202604` 조건이며 공통 vendor 값은 34다.
- R2 `/system/etc/selinux/plat_sepolicy.cil:73519–73552`에 `system_suspend`의 `sysfs_power` 읽기·쓰기, `sysfs_suspend_stats`·`sysfs_wakeup`·`sysfs_wakeup_reasons` 읽기가 있다. `config_useAutoSuspend=true`는 양쪽 공통이다.
- ROW `/system/bin/charger`와 `/system/build.prop:193`의 `ro.charger.enable_suspend=1`은 R2에서 빠졌다. ROW 실행 파일에 이 키가 있다. 양쪽 공통 `/vendor/etc/init/android.hardware.health-service.qti.rc:8`은 충전 전용 모드에서 `/vendor/bin/hw/android.hardware.health-service.qti --charger`를 실행한다. 이 차이를 정상 부팅 후 절전 실패의 근거로 사용하지 않는다.

화면 꺼짐, Doze 진입, 커널 suspend 성공, 깨운 뒤 주변기기 복구를 각각 기록한다. `/sys/power/mem_sleep`에 보이는 모드와 실제 성공 횟수·실패 원인을 확인하기 전에는 깊은 절전 성공으로 분류하지 않는다. USB 디버깅 케이블, PD 급전, 외부 화면, BLE 기기 연결이 결과를 바꿀 수 있다.

## 7. Phone Link, Cross-Device Services, Google Play services

### 7.1 실제 패키지와 빌드 시점

표의 SDK는 min / target / compile 순서다. 버전은 해당 APK 안의 바이너리 매니페스트에서 읽었다. `com.google.android.gms`와 `com.google.android.gmssystem`은 역할과 버전 코드가 다르다.

| 패키지 | ROW의 versionName · versionCode · SDK | R2의 versionName · versionCode · SDK |
| --- | --- | --- |
| `com.google.ambient.streaming` | `1.0` · 1000000 · 34 / 35 / 36 | `1.1.2` · 1000002 · 34 / 36 / 37 |
| `com.google.android.gms` | `25.38.30 (260400-807569344)` · 253830035 · 35 / 36 / 36 | `26.22.43 (260400-971486898)` · 262243035 · 35 / 37 / 37 |
| `com.android.vending` | `48.1.28-31 [0] [PR] 811267161` · 84812830 · 31 / 35 / 36 | `52.4.41-31 [0] [PR] 953053140` · 85244130 · 31 / 37 / 37 |

- CDS 경로는 ROW `/product/priv-app/CrossDeviceServices/CrossDeviceServices.apk` 29,122바이트, R2 `/product/priv-app/AmbientStreaming/AmbientStreaming.apk` 37,403바이트다.
- GMS 경로는 ROW `/product/priv-app/GmsCore/GmsCore.apk` 196,153,215바이트다. R2 `/product/apex/com.google.android.gmssystem.prodvic.apex`의 외피는 `com.google.android.gmssystem` `26.22.43-0`(2622430)이다. 안쪽 `/apex/com.google.android.gmssystem/priv-app/PrebuiltGmsCoreVic@CL3B.260622.276.R2/PrebuiltGmsCoreVic.apk`가 실제 GMS이며 224,347,853바이트다. `/product/priv-app/PrebuiltGmsCore/m/independent/`의 부속 APK와 구별했다.
- Play Store는 양쪽 모두 `/product/priv-app/Phonesky/Phonesky.apk`에 있다. 크기는 95,442,231 → 109,552,930바이트다.

**날짜의 근거와 한계** — CDS의 `classes.dex` ZIP 시각은 각각 2010-01-01과 2009-01-01로 정규화돼 있다. 매니페스트의 `com.google.android.build.data.properties` 메타데이터에서 리소스 ID를 따라 `aapt2 dump resources`로 `raw/build_data`를 찾았다. 아래 시각은 protobuf 두 번째 필드의 정수를 Unix 초로 해석한 **빌드 시점 추정치**다. 필드의 공식 스키마, 설치일, 출시일, 서명 시점은 확인하지 않았다.

| 앱과 리소스 ID ROW → R2 | 내부 경로 | ROW 값 · UTC | R2 값 · UTC |
| --- | --- | --- | --- |
| CDS `0x7f010000` 공통 | `res/YA.pb` | 1743816585 · 2025-04-05 01:29:45 | 1776474223 · 2026-04-18 01:03:43 |
| GMS `0x7f140018` → `0x7f14001c` | `res/YA3.pb` | 1758008396 · 2025-09-16 07:39:56 | 1787778270 · 2026-08-26 21:04:30 |
| Play Store `0x7f13001b` → `0x7f13001c` | `res/YA3.pb` | 1758794474 · 2025-09-25 10:01:14 | 1784854618 · 2026-07-24 00:56:58 |

### 7.2 기본 CDS는 부트스트랩 APK다

`dexdump`로 열어 본 ROW `classes.dex`는 1,048바이트·클래스 2개, R2는 1,416바이트·클래스 3개다. 양쪽 매니페스트의 `application`은 `com.google.ambient.streaming.BootstrappingApplication`이다. ROW DEX에는 `com.google.ambient.streaming.core.BootstrappingApplication`처럼 `core`가 추가된 이름이 보인다. 이 차이의 런타임 영향은 미확인이다. 양쪽에 `enabled=false`인 `com.google.android.build.data.PropertiesServiceHolder`가 있다. R2는 `com.google.ambient.streaming.service.CdsNotificationListenerService`도 등록한다. `enabled=true`, `exported=true`이며 `android.permission.BIND_NOTIFICATION_LISTENER_SERVICE`로 보호된다.

**두 기본 APK의 `activity`와 `activity-alias` 선언은 모두 0개다.** [기존 진단기](../scripts/lib/phone_link_activity_headers_v2.awk#L27)가 찾는 `.multidevicesync.appcast.receiver.launcher.RemoteAppsLauncherActivity`는 기본 파일에 없다. [기존 Phone Link 조사](phone-link-analysis.md)의 증상과 연결하려면 그때 사용된 설치 버전, 현재 사용자, 업데이트된 APK나 split 존재 여부가 필요하다. 이 파일로 과거 탐색 실패의 단일 원인을 확정할 수 없다. 출고 파일만 있는 상태에서 해당 액티비티를 못 찾았다는 사실을 BLE 검색 실패로 분류하지 않는다.

### 7.3 권한 누락 여부와 오버레이

[CDS 권한별 대조표](../patches/tb710fu/peripherals/evidence/phone-link.tsv)의 77행은 두 매니페스트 요청의 합집합 75개와 별도 확인한 `ACCESS_LOCAL_NETWORK`·`ACCESS_FINE_LOCATION`이다. `1`은 해당 파일에 명시된 항목이다. `r2_framework_protection_hex`는 R2 `framework-res.apk!AndroidManifest.xml`의 `protectionLevel` 원시값이다.

| 항목 | ROW | R2 |
| --- | --- | --- |
| 고유 `uses-permission` | 29 | 75. ROW의 29개를 포함해 46개가 증가했다. |
| CDS `privapp-permissions` | `/product/etc/permissions/privapp-permissions-google-product.xml:447`의 14개 | `/product/etc/permissions/privapp-permissions-google-p.xml:914`의 49개 |
| CDS 기본 권한 예외 | 해당 블록을 찾지 못함 | `/product/etc/default-permissions/default-permissions_com.google.ambient.streaming.xml:29`의 16개, 모두 `fixed=false` |
| `allow-in-power-save` | `/product/etc/sysconfig/google.xml:8,15`에 GMS와 CDS | 같은 경로 23행에 GMS. CDS 항목은 확인하지 못함. |
| 필수 기능 | `android.software.companion_device_setup` | 동일 |

- 각 이미지의 프레임워크에서 `protectionLevel & 0x10`인 CDS 요청 중 같은 이미지의 해당 `privapp` 목록에 없는 항목은 **각각 0개**다. 이 검사는 서명·역할·사용자별 승인이나 AppOps를 검증하지 않는다. R2 기본 예외에는 `BLUETOOTH_SCAN`, `BLUETOOTH_CONNECT`, `BLUETOOTH_ADVERTISE`, `NEARBY_WIFI_DEVICES`, `POST_NOTIFICATIONS` 등이 있다.
- R2 GMS는 고유 요청 399개, ROW는 379개다. R2 제품 XML의 GMS 블록은 140행·고유 139개이고, APEX `/apex/com.google.android.gmssystem/etc/permissions/privapp_allowlist_com.google.android.gmssystem.xml`은 138행·고유 137개다. 같은 `0x10` 검사에서 각 목록 밖의 요청은 0개였다. ROW 제품 목록은 120개다. R2 기본 CDS는 target 36이며 `ACCESS_LOCAL_NETWORK`를 요청하지 않는다. R2 GMS는 target 37이고 그 권한과 `NEARBY_WIFI_DEVICES`를 모두 요청한다. 실제 호출 앱과 업데이트된 매니페스트를 확인하기 전에 권한을 추가하지 않는다.
- `/vendor/etc/permissions/handheld_core_hardware.xml:54` 및 R2 `/system/etc/permissions/features.xml:59`에 필수 기능이 있다. `/system/app/CompanionDeviceManager/CompanionDeviceManager.apk`는 16(36) → 17(37)이며 양쪽 `config_enableVirtualDeviceManager=true`다. Bluetooth·BLE·Wi-Fi·Wi-Fi Direct 기능 XML은 양쪽 vendor에 있다. R2는 `android.hardware.wifi.rtt`도 선언한다. 조사한 기능 XML에서 UWB 선언은 확인하지 못했다. 기본 CDS가 필수로 요구한 기능은 위 한 개다.
- `/vendor/etc/vintf/manifest/android.hardware.wifi-service.xml`의 `IWifi/default`와 `android.hardware.wifi.hostapd.xml`의 `IHostapd/default`는 버전 노드를 생략했다. `android.hardware.wifi.supplicant.xml`은 `ISupplicant/default` v2다. R2 `/system/etc/vintf/compatibility_matrix.8.xml:671–691`에도 각각 같은 형식의 항목이 있다. Wi-Fi Direct의 실제 사용 여부는 확인하지 않았다.
- 직접 노출된 RRO 매니페스트 ROW 83개, R2 80개 중 CDS를 직접 대상으로 하는 항목은 양쪽 모두 0개다. **R2에는 간접 연동 설정이 있다.** `/product/overlay/GoogleConfigOverlay.apk`의 `string/config_defaultListenerAccessPackages`(`0x7f060011`)에 `com.google.ambient.streaming`이 들어간다. 같은 APK의 `array/config_companionDevicePackages` 두 항목은 Wear·Glasses 동반 앱이다. 이 배열에 CDS가 없다는 이유로 추가하지 않는다. 실제 알림 접근 승인과 활성 RRO는 확인해야 한다.
- R2 `/product/overlay/GmsCore{MultiDevicesInternetSharing,NearbyMigration,NearbySharing,Ota}DesktopOverlay.apk` 네 개는 `com.google.android.gms`를 대상으로 한다. 조사한 리소스는 설명 문구이며 Phone Link의 서버 기능 플래그나 계정 자격을 입증하지 않는다.

### 7.4 사용자 0에서만 검사하면 놓치는 것

R2 `/system_ext/etc/build.prop:25`에는 `ro.fw.mu.headless_system_user=true`가 있다. `/product/etc/sysconfig/preinstalled-packages.xml:465–467`에서 CDS는 `FULL` 사용자에만 지정된다. GMS APEX의 `etc/sysconfig/preinstalled_packages_com.google.android.gmssystem.xml:4–8`에는 `SYSTEM`, `FULL`, `PROFILE`이 있고 Bluetooth APEX의 `etc/sysconfig/preinstall_allowlist_com.google.android.bluetooth.xml:21–22`에는 `SYSTEM`과 `FULL`이 있다.

`/product/overlay/GooglebookPortMainUser.apk`는 정적 priority 999로 `config_experimental_designateMainUser=true`를 선언한다. `config_hsumBootStrategy`는 R2 `framework-res.apk` 기본 0, `HsuAsLoginConfigOverlay.apk` priority 2에서 1이다. `HsumDefaultConfigOverlay.apk`에는 다른 다중 사용자 설정이 있다. 실제 로그인 사용자 ID를 0·10·11로 가정하지 않는다. 먼저 포그라운드 사용자와 메인 사용자를 구분한다.

[절전 예외 XML](../patches/tb710fu/peripherals/phone-link/ambient-idle.xml)은 ROW에서 확인한 한 항목만 담는다. 실행 가능한 버전으로 업데이트한 뒤 화면을 켰을 때 연결에 성공하고 유휴 상태에서만 재현되며, 이미 다른 경로로 예외가 주어지지 않았을 때 시험한다. 첫 탐색 자체가 실패하면 이 실험의 우선순위는 낮다.

## 8. 빌드 식별자, Play·Perks·인증의 관찰 한계

| `/system/build.prop` | ROW | R2 |
| --- | --- | --- |
| `ro.build.id` | `BP2A.250605.031.A3` | `CL3B.260622.276.R2` |
| `ro.build.version.incremental` | `TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327` | `16560795` |
| `ro.build.version.release` / `sdk` / `sdk_full` | 16 / 36 / 36.0 | 17 / 37 / 37.1 |
| `ro.build.version.security_patch` | 2026-03-05 | 2026-09-01 |
| `ro.build.date.utc` | 1774606810 · 2026-03-27 10:20:10 UTC | 1791567402 · 2026-10-09 17:36:42 UTC |
| `ro.build.type` / `ro.build.tags` | `user` / `release-keys` | `user` / `release-keys` |
| `ro.build.product` | `qssi_64` | `desktop` |
| `ro.system.build.fingerprint` | `Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/ZUI_17.5.04.059_260327_ROW:user/release-keys` | `Android/desktop_system/desktop:17/CL3B.260622.276.R2/16560795:user/release-keys` |

R2 `/product/etc/build.prop:5–12`의 모델은 `XPS Googlebook`이고 제품과 `/system_ext/etc/build.prop:12`의 지문은 `Dell/mica/mica:17/CL3B.260622.276.R2/16560795:user/release-keys`다. 양쪽의 **`/vendor/build.prop:19–27,98–103`은 Android 14 / SDK 34**, `UKQ1.250123.001`, 패치 2025-01-05, `ro.board.api_level=34`, `ro.product.first_api_level=35`, `ro.board.platform=pineapple`이다. vendor 증분 문자열에는 A16이 들어간다. 실제 부팅 후 합성되는 `ro.build.fingerprint`는 위 파티션별 필드와 따로 기록해야 한다.

| 관찰 대상 | 확인한 파일과 부재 범위 | 판정 한계 |
| --- | --- | --- |
| GSC·TPM | 양쪽 내장 설정에 `# CONFIG_TCG_TPM is not set`이 있다. R2에는 `/system/bin/gscd`, `/system/etc/vintf/manifest/manifest_gscd.xml`의 `IGsc/default`, `/system/etc/init/gscutil.rc:16`의 `wait /dev/tpm0 10`이 남아 있다. `/system_ext/etc/init/gb-tb710fu-gsc-capability.rc`가 `android.system.desktop.security.gscd`를 `override`·`disabled`로 정의한다. | 이 커널에서 TPM 기반 경로가 준비됐다는 증거가 없다. RC의 대기 구문만으로 실제 지연을 산정하지 않는다. |
| Chrome EC | 조사한 커널 설정과 ROW DLKM 목록에서 Chrome EC 드라이버를 확인하지 못했다. R2 `/system/bin/timberslide`와 `/system/etc/init/timberslide.rc`의 `--name cros_ec`는 남아 있다. `/system_ext/etc/init/gb-tb710fu-timberslide-capability.rc`가 자동 시작을 끈다. | 하드웨어 부품 실장 여부나 태블릿 자체 컨트롤러 종류는 이 파일만으로 판정할 수 없다. |
| Lenovo·QTI 보안 서비스 | 양쪽 `/vendor/etc/vintf/manifest/android.hardware.security.keymint-service-qti.xml`은 KeyMint v3 `IKeyMintDevice/default`를 선언한다. `manifest_pineapple.xml:28,33`에는 `strongbox` 인스턴스가 있다. `/vendor/etc/permissions/sku_pineapple/android.hardware.strongbox_keystore.xml:25`는 버전 300이다. `android.hardware.security.keymint-service-spu-qti.rc:5–11`은 `pineapple`·`niobe` SKU 조건을 검사한다. | 실제 SKU, 활성 인스턴스, 프로비저닝, 원격 검증 결과는 미확인이다. |
| Play Store·Perks | 양쪽에 GMS·Play Store와 vendor `android.hardware.keystore.app_attest_key.xml`·`android.software.device_id_attestation.xml`이 있다. R2 `/system_ext/priv-app/com.android.desktop.serviceability/com.android.desktop.serviceability.apk`는 17(37)이다. 검사한 APK 패키지명과 경로에서 독립 Perks 앱은 찾지 못했다. | 앱 탑재, `release-keys`, `android.hardware.type.pc` 또는 서비스 선언으로 Play Protect 인증·혜택 자격·서버 판정을 알아낼 수 없다. |

도착 후 공식 Play Store의 기기 인증 표시와 실제 혜택 화면에 표시된 결과만 별도로 기록한다. 현재 Play 인증 상태는 **미확인**이다. 인증·무결성·기기 식별을 바꾸는 패치는 없다.

## 9. SELinux에서 확인한 공백과 실패한 검증

### 9.1 사라진 것은 어느 쪽 서비스인가

R2 `/vendor/etc/selinux/plat_sepolicy_vers.txt`는 `34.0`이다. `/system/etc/selinux/mapping/34.0.cil:2420,2496`은 `sysfs_34_0`에 `sysfs_typec`와 `sysfs_usb_pd` 등을 포함하고 `system_server_34_0`를 `system_server`에 연결한다. 앞에서 본 vendor HAL의 타입·서비스 이름은 보존돼 있다. 아래 항목은 ROW `/system_ext/etc/selinux/`에서 확인했으며 R2 대응 정책에서 찾지 못했다.

| 원본 위치 | 이름 | 타입 또는 규칙 |
| --- | --- | --- |
| `system_ext_service_contexts:36,39` | `zuibattery`, `lenovokeyboard` | `zuibattery_service`, `zui_keyboard_manager_service` |
| 같은 파일 48, 53–54행 | `zui_pen_haptic`, `zui_input_manager`, `zui_stylus_pen_manager` | 첫 항목은 `zui_pen_haptic`, 나머지는 `zui_input_manager_service` |
| `system_ext_property_contexts:164–165` | `ro.lenovo.pen_info`, `ro.lenovo.pen.event.name` | `lenovo_pen_prop`. 속성 라벨이며 실제 값은 확인하지 못했다. vendor의 `ro.vendor.config.lgsi.*`와 이름이 다르다. |
| `system_ext_sepolicy.cil:2081,2086,2136,2146,2168,2277` | `system_server` | 배터리 검색, 키보드·펜 햅틱·입력 서비스 등록과 검색, 펜 속성 파일 읽기 |

[ZUI 초안](../patches/tb710fu/peripherals/zui/)은 서비스 다섯 이름과 속성 두 이름을 분리한다. R2 `plat_sepolicy.cil:71491`이 이미 `system_server_service`에 등록·검색 권한을 주므로 배터리 타입은 해당 그룹에서 제외했다. 원래 서버와 접근 계약이 복원되기 전까지 이 조각을 적용하지 않는다. 과거 앱용 광범위한 타입 그룹과 클라이언트 허용을 옮기지 않았다.

### 9.2 재구성 검사는 통과하지 못했다

ROW `/odm/etc/selinux/precompiled_sepolicy.{plat,system_ext,product}_sepolicy_and_mapping.sha256`의 내용과 세 파티션의 대응 값을 비교했다. ROW 조합은 **3/3개 일치**, ROW ODM과 R2 시스템 조합은 **0/3개 일치**했다. ROW 사전 컴파일 정책을 R2에서 그대로 재사용할 수 있다고 가정하지 않는다.

Debian `secilc` 3.4는 정책 구문 처리에서 중단됐다. 3.12에서는 `-m -M true -G -c 33`으로 다음 입력을 순서대로 주었다. `P`, `E`, `G`, `V`는 각각 `/system`, `/system_ext`, `/product`, `/vendor` 아래 `etc/selinux` 디렉터리다.

```text
P/plat_sepolicy.cil  P/mapping/34.0.cil  P/mapping/34.0.compat.cil
E/mapping/34.0.cil  E/mapping/34.0.compat.cil  E/system_ext_sepolicy.cil
G/mapping/34.0.cil  G/product_sepolicy.cil
V/plat_pub_versioned.cil  V/vendor_sepolicy.cil
```

| 입력 | 로그의 `neverallow check failed` 행 수 | 결과 |
| --- | ---: | --- |
| ROW 원본 | 50 | 실패 |
| R2 원본 | 89 | 실패 |
| R2와 ZUI CIL 초안 두 개 | 89 | 실패, R2 원본과 오류 로그가 바이트 단위로 동일 |

첫 오류는 양쪽 `vendor_sepolicy.cil:7779`의 `execute_no_trans` 검사다. R2에서는 `vendor_sepolicy.cil:3908–3909,3962–3963`의 Lenovo 배터리·디스플레이 서비스 타입과 `servicemanager_34_0` 사이 Binder 규칙도 표시됐다. R2 두 로그의 SHA-256은 `d6285c455b289f68b0cdfcbb29a491b903fed02a319eaeaa14fbc7c29ea099d4`였다. 숫자는 텍스트 행 수이며 실기기 AVC 발생 횟수가 아니다. 순정도 실패했으므로 이 실험으로 부팅 실패, 원인 정책, 초안의 적합성을 어느 쪽도 확정할 수 없다. 플랫폼 빌드와 같은 정책 도구·입력 선택, 컨텍스트 검사, 실기기 enforcing 상태와 해당 동작 직후의 거부 기록이 필요하다.

## 10. 도착 첫날 우선순위

### P0 · 순정 상태를 보존하고 측정하기

1. **첫 변경 전에** 순정 빌드·SKU·활성 슬롯·커널·실제 사용자·연결 장비를 기록한다. `/proc/device-tree/region_country` 또는 `/sys/firmware/devicetree/base/region_country`의 실제 값, 펜·홀·충전 노드, 현재 모듈, `/vendor/bt_firmware`가 읽히면 버전만 확인한다. 이 문서의 ROW와 빌드가 다르면 차이를 따로 남긴다.
2. 태블릿 단독, 키보드·펜, 동일 Bluetooth 수신기, 동일 DP 케이블·모니터 조합을 나눠 [순정 수집기](../scripts/capture-stock-baseline.sh)로 저장한다. DP 연결 중에는 데이터 케이블이 포트를 점유하므로 사용 가능한 무선 디버깅 경로를 미리 확인한다. 수집 결과는 개인 보관한다.
3. 수정하지 않은 R2를 시험할 수 있게 된 뒤 동일 조건에서 [대조 스크립트](../scripts/verify-12gb-peripherals.sh)를 실행한다. 아래 예시는 서로 다른 두 부팅 상태에서 각각 실행하는 읽기 전용 수집이다. `SERIAL`은 그때 연결된 장치, `CAPTURE`는 개인 보관용 상위 경로다. 두 출력 디렉터리는 새 경로를 쓴다.

```sh
# 순정에서
./scripts/capture-stock-baseline.sh -s "$SERIAL" --label keyboard-pen-bt-dp \
  --out "$CAPTURE/row-attached"

# 이후 수정하지 않은 R2에서
./scripts/verify-12gb-peripherals.sh -s "$SERIAL" --label keyboard-pen-bt-dp \
  --diff "$CAPTURE/row-attached" --out "$CAPTURE/r2-attached"
```

종료 코드 2는 수집 중 경고나 미확인 항목이 있다는 뜻이다. `status.tsv`와 해당 파일의 접근 오류부터 확인한다. `PASS`도 관찰한 신호의 존재를 뜻하므로 아래 동작을 별도로 시험한다. 원시 로그, Bluetooth 주소, 알림 본문, 계정, 기기 일련번호는 보고서나 공개 저장소에 남기지 않는다.

### P1 · 첫 실패 지점 분리

| 순서 | 시험 | 통과 근거와 다음 조사 |
| --- | --- | --- |
| 1 | 정상 부팅과 공통 기반 | `kernel.txt`·`modules.txt`·`sys_module.txt`·`services.txt`·`lshal.txt`를 비교한다. HAL 미등록·모듈 누락이면 DLKM·실제 DTBO·펌웨어·해당 시점 AVC를 먼저 본다. |
| 2 | Phone Link 업데이트 전후 | `am get-current-user`와 `cmd user get-main-user`를 확인한다. 해당 사용자의 `pm path --user USER com.google.ambient.streaming`, GMS, Play Store 버전과 split을 기록한다. 정상 업데이트 후 같은 검사를 반복한다. 실행 화면이 생긴 뒤에도 실패하면 [Phone Link 플레이북](phone-link-analysis.md)의 사용자·권한·탐색 기록을 대조한다. |
| 3 | 포고와 터치패드 | 탈착 3회 동안 두 노드의 생성·제거, 문자 입력, 한·영 전환, 커서, 두 손가락 스크롤, 클릭을 확인한다. `dumpsys_input.txt`에서 적용된 IDC·KL을 읽고 테스트 버튼의 `MSC_SCAN`과 뒤따르는 키 이벤트만 대조한다. 일반 키가 정상일 때 특수 키 초안을 한 번에 하나씩 검토한다. |
| 4 | 펜과 충전 | 블루투스 페어링 전후 필기·호버·필압·기울기·손바닥 거부·버튼을 각각 확인한다. 홀 부착 표시와 충전 표시는 별도로 기록하고, 완충 전 같은 시간 간격의 배터리 증가 여부를 본다. 압력이 보이는데 버튼만 실패하면 디지타이저 대신 버튼 경로부터 조사한다. |
| 5 | Bluetooth | 첫 페어링, 재연결, 기본 재생, 통화 마이크, 협상된 코덱, LE Audio 지원 수신기 연결 순서로 기록한다. `bluetooth.txt`·`audio.txt`·`audio_policy.txt`와 실제 `getprop`을 대조한다. 코덱 제한을 고쳐도 검색 실패까지 해결됐다고 보지 않는다. |
| 6 | DP와 오디오 | 직접 연결과 PD 허브에서 양쪽 커넥터 방향, 재연결, 실제 해상도·주사율, 화면과 소리를 기록한다. `typec.txt`·`drm.txt`·`display.txt`·`audio_policy.txt`에서 첫 차이를 찾는다. |
| 7 | 절전과 복귀 | 단독 상태부터 화면을 끄고 USB 급전과 지속 ADB 폴링을 중단한다. 같은 길이의 구간 전후 `suspend.txt`·`suspend_control.txt`의 성공·실패 증가량과 깨운 원인을 본다. 그다음 키보드, 펜, Bluetooth, DP를 하나씩 추가해 복귀 후 입력·오디오·화면을 재검사한다. |

3회 탈착은 첫날 반복성을 확인하기 위한 제안이다. 절전 카운터를 읽을 수 없을 때는 접근 거부로 표시하고, 화면 꺼짐이나 배터리 감소량만으로 커널 절전 성공을 판정하지 않는다. `/sys/power/wakeup_count`를 직접 대기 읽기하거나 공장 진단 노드를 일괄 읽지 않는다.

### P2 · 재현된 차이만 실험하기

[초안 안내서](../patches/tb710fu/peripherals/README.md)의 조건을 만족할 때만 별도 로컬 빌드에 하나씩 넣는다. **기준 R2 → 후보 하나 → 기준 R2** 순서로 같은 조합에서 재현하고 회귀가 있는지 확인한다. ZUI 정책·독점 서비스·지역 변경은 입력 및 Bluetooth 실험과 분리한다. 실제 장치가 오기 전에 확인한 범위는 파일 대조, DEX·ELF·리소스 읽기, 설정 초안 생성·역적용, DTS 재컴파일까지다. Bluetooth 패치 8개는 각각 적용 후 영향을 받는 키와 역적용 후 원본 바이트를 확인했다. 실물 부팅·페어링·충전·영상·절전·Phone Link 연결·Play 인증 결과는 아직 없다.

## 11. 원본 대조를 다시 확인하는 방법

예시에서 `ROW7Z`는 위 순정 아카이브, `R2_DIR`은 배포본 디렉터리다. 두 명령은 원시 이미지를 표준 출력으로 흘려보내고 해시만 남긴다. `super_7.img`는 ROW vendor에 대응한다. 이미지 자체의 해시가 달라질 경우 파일별 표로 차이를 좁힌다.

```sh
7zz x -so "$ROW7Z" '*/image/super_7.img' | shasum -a 256
gzip -dc "$R2_DIR/vendor.img.gz" | shasum -a 256
```

- 파일 시스템을 다시 읽을 때는 분리한 임시 공간에서 이미지 하나만 열고, ext4는 `debugfs -R 'ls -l /'`와 `dump`·`rdump`, EROFS는 `fsck.erofs --extract`로 확인한다. 각 단계 성공·실패와 무관하게 해당 임시 이미지와 추출 트리를 지운다. 표의 `/system/` 경로는 이미지 안의 `system/` 디렉터리를 포함한다.
- `vendor_boot`의 헤더 크기와 램디스크 크기를 각각 페이지에 맞춰 올림한 뒤 DTB 크기만큼 읽는다. 각 FDT의 두 번째 big-endian 32비트 값으로 다음 DTB를 찾는다. `dtbo.img`는 Android DT 테이블의 entry 크기와 offset을 사용한다. `dtc -I dtb -O dts`, `objdump -dr -j .text`로 위 노드와 입력 이벤트를 다시 찾을 수 있다.
- APEX의 `apex_payload.img`를 별도로 열어 실제 APK를 확인한다. `aapt2 dump xmltree APK --file AndroidManifest.xml`, `aapt2 dump resources APK`, `dexdump -d APK`로 매니페스트·리소스·코드 경로를 구분한다. 부트스트랩 파일이 실제 사용 중인 앱인지 확인하려면 실기기의 사용자별 패키지 경로를 다시 대조해야 한다.
- 마지막에 임시 추출 볼륨이 비어 있음을 확인하고 감사용 컨테이너와 볼륨 디렉터리를 제거했다. 감사용 컨테이너 잔여 0개, 저장소 내 1 GiB 초과 파일 0개, 작업 폴더 내 추출 이미지·APK·모듈 0개였다. 원본 자산은 보존했다. 근거 표와 초안은 `patches/tb710fu/peripherals/`에만 두었다.
