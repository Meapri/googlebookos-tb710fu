# TB710FU 오디오(쿼드 스피커·마이크)·Bluetooth·USB-C DP 오디오 최적화 감사

대상 이미지:
- **R2**: `googlebookos-tb710fu-alpha1-r2-device-20261021` (Android 17 `CL3B.260622.276.R2`, `/product/etc/build.prop` SHA-256 `0688ac46882f7d9fc7e0004b68530c5b88405cc9c52e95e3ead61c4720d5c841`)
- **순정 ROW 059**: `TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327` (`super_2..7` + `BTFM.bin`)

패치 위치: [`patches/tb710fu/opt/audio-bt/`](../patches/tb710fu/opt/audio-bt/README.md) (기존 Phase 2 [`a2dp.patch`](../patches/tb710fu/peripherals/bluetooth/a2dp.patch)·[`le-profiles.patch`](../patches/tb710fu/peripherals/bluetooth/le-profiles.patch)·[`le-offload.patch`](../patches/tb710fu/peripherals/bluetooth/le-offload.patch)와 충돌 없이 적층 가능).

---

## 1. 파티션별 대조 요약 (R2 vs 순정 059 ROW)

| 영역 | `vendor` (공통 여부) | `product` / `system` / `system_ext` 핵심 차이 | 판정 및 조치 |
| --- | --- | --- | --- |
| **BT MSFT HCI Opcode** | 동일 (Qualcomm WCN7850 / Hamilton, `BTFW.HAMILTON.2.0.1-00442-PATCHZ-1`) | R2 `product/etc/build.prop:158-160`에 Dell/Intel용 `bluetooth.hci.msft_vendor_opcode=64542` (`0xFC1E`) 잔존. 순정 ROW는 미설정. | **필수 수정** (`01-bt-msft-qcom-fix.patch`) |
| **BT 절전 ACL 해제** | 동일 (`ttyHS0` UART + `btpower.ko`) | R2 `product/etc/build.prop:151-154`에 노트북 S3/S0ix용 `bluetooth.power.suspend.{disconnect_acl,scan_mode_none,stop_le_scan,pause_advertisement}.enabled=true` 활성화. 순정 ROW는 전부 미설정. | **권장 수정** (`02-bt-suspend-keep-acl.patch`) |
| **BT A2DP / LE Audio UI** | 동일 (`sbc-aac-aptx-aptxhd-ldac`, `lib_bt_ble.so` LC3, LE 프로필 8개 `true`) | Phase 2가 A2DP·LE 프로필·오프로드를 풀어도 R2 `product/etc/build.prop:74,84`의 `persist.bluetooth.leaudio.toggle_visible=false`와 `ro.bluetooth.leaudio_switcher.supported=false`가 남아 설정 UI 토글이 숨겨짐. | **권장 보완** (`03-bt-leaudio-ui-toggle.patch`, `le-profiles.patch` 이후 적층) |
| **쿼드 스피커 & Dolby** | 동일 (4× Awinic AW882xx `TDM-LPAIF-RX-SECONDARY` 4ch, `vendor.dolby.hardware.dms@2.0-service`, `dax-default.xml`, `sku_pineapple/audio_effects.xml`) | R2 `libeffectsconfig.so`가 `ro.boot.product.vendor.sku`로 `/vendor/etc/audio/sku_pineapple/audio_effects.xml`을 정상 탐색. 순정 `system_ext`의 `daxService.apk`(UI/프로필 전환 앱)만 R2에 없음. | **변경 보류** (벤더 HAL·기본 `Dynamic` 프로필 intact, ZUI APK 무리한 이식 금지) |
| **오디오 오프로드** | 동일 (`audio.offload.video=true`, `audio.deep_buffer.media=true`, `aaudio.mmap_policy=2`) | 순정 `product/etc/build.prop:68`의 `audio.offload.min.duration.secs=30`이 R2에서 누락되어 AOSP 기본값(60초) 사용. (`audio.sys.*` 3종은 R2 `services.jar` 미소비로 제외) | **선택 적용** (`04-audio-offload-row-tuning.patch`) |
| **마이크 HAL & Unprocessed** | 동일 (`CODEC_DMA-LPAIF_RXTX-TX-3`, `amic1`+`amic3`, `TX_DEC0/2=84`, `ADC1/2=12`, Fluence ECNS, `aec`/`ns`, `unprocessed-hdr-mic-*`) | R2 `FrameworksResCommon_Sys.apk` (priority 100)가 `config_supportAudioSourceUnprocessed=false`로 오버라이드(순정 ROW는 `true`). | **선택 RRO** (`rro-audio-hdmi/`, `true` 복원) |
| **USB-C DP / HDMI 오디오** | 동일 (`PAL_DEVICE_OUT_AUX_DIGITAL` / `HDMI` → `DISPLAY_PORT-RX`, `display-port`, `vendor.audio.feature.display_port.enable=true`) | R2 `framework-res.apk` (`0x01110147`)가 `config_deprioritizeHdmiAudioDefault=true`로 설정되어 부팅 시 HDMI/DP를 미디어 비기본 출력으로 등록. | **선택 RRO** (`rro-audio-hdmi/`, `false` 시 자동 전환) |

---

## 2. 바이너리 검증 근거

### 2.1 Intel `0xFC1E` MSFT HCI Opcode 충돌 (`libbluetooth_jni.so`)

R2 `/system/apex/com.google.android.bt.apex` 내부 `lib64/libbluetooth_jni.so`의 `packages/modules/Bluetooth/system/gd/hci/msft.cc`를 AArch64 디어셈블리로 확인했다:

- `0xf0f3f0` (`android::sysprop::BluetoothProperties::msft_vendor_opcode`): `"bluetooth.hci.msft_vendor_opcode"`를 읽고, `Controller` vtable(`0xf9a9b8` → `0xdd39b0`)을 통해 `MsftExtensionManager::impl::start()`(`0xdbc890..0xdbc9bc`)로 전달한다.
- **`bluetooth.core.le.use_msft_hci_ext`는 R2 전체 BT 스택에서 읽히지 않는다.** 대신 `msft_vendor_opcode`가 0이 아니면(`tst w0, #0xffff; b.eq 0xdbc9bc`) 즉시 `msft_supported_ = true`(`0xdbc8dc: strb w9, [x20, #0x1a]`)를 설정하고 `"MSFT opcode 0x{:04x}"`를 기록한 뒤 **`0xFC1E` + subcommand `0x00` (`MSFT_READ_SUPPORTED_FEATURES`) 벤더 HCI 명령을 무조건 송신**한다.
- TB710FU의 BT 칩은 Intel이 아니라 **Qualcomm WCN7850(Hamilton)**이다(`libbluetooth_jni.so` 기준 Qualcomm MSFT opcode는 `0xFD70`, Intel은 `0xFC1E`). 순정 059 ROW는 MSFT 속성을 전혀 설정하지 않고 Google 표준 APCF 스캔 오프로드를 사용한다.
- `01-bt-msft-qcom-fix.patch`로 `bluetooth.hci.msft_vendor_opcode=64542`를 제거하면 `w0 == 0`으로 분기(`0xdbc9bc`, `"MSFT extension is not supported."`)해 매 BT 기동 시 발생하는 오송신과 `MSFT Read supported features failed` 오류(`0xdbe344`) 및 초기 `msft_supported_=true` 레이스를 원천 차단한다.

### 2.2 화면 꺼짐/절전 시 ACL 강제 해제 (`BluetoothGoogle.apk`)

R2 `BluetoothGoogle.apk!classes.dex` 디어셈블리 결과:

- `AdapterService.init()`(`0x190848..0x1908a4`)는 `bluetooth.power.suspend.{disconnect_acl,scan_mode_none,stop_le_scan,pause_advertisement}.enabled` 4개 중 하나라도 `true`이면 `AdapterSuspend`를 생성한다.
- `DisplayListener.onDisplayChanged()`(`0x19ae78..0x19aef0`)가 화면 꺼짐(`isScreenOn=false`, `!isInteractive()`)을 감지해 `AdapterSuspendStateMachine` → `AdapterSuspend.handleSuspend()`(`0x19502c`)를 호출한다.
- `mDisconnectAclOnSuspend=true`일 때 `handleSuspend()`는 `LeAudioService.setSystemSuspended(true)`, `clearEventFilter()`, `disconnectProfiles()`(ASHA·HID Host 관리/해제), **`disconnectAllAcls()`**를 실행한다. `handleResume()`(`0x194ed4`)은 `mLastActiveAudioDevices`만 재연결을 시도하므로 BLE Tab Pen Pro(`17ef:61a1`)·BLE 키보드/마우스·Phone Link BLE 링크가 끊기거나 지연되고, 화면을 끈 상태의 BT 오디오 재생도 중단될 수 있다.
- 이는 Dell/Mica(x86 노트북 S3/S0ix USB BT) 설정이며, 순정 059 ROW는 4개 모두 비활성이다. `02-bt-suspend-keep-acl.patch`는 4개를 `false`로 통일해 순정과 동일하게 `AdapterSuspend` 생성 자체를 막는다. (단일 변수 격리가 필요하면 기존 `patches/tb710fu/peripherals/bluetooth/sleep-*.patch`를 개별 시험할 수 있다.)

### 2.3 Phase 2 LE Audio 패치 이후 숨겨진 설정 UI (`SettingsGoogle.apk` & `BluetoothGoogle.apk`)

- `SettingsGoogle.apk!classes2.dex`의 `BluetoothDetailsProfilesController.updateLeAudioConfig()`(`0x27ee00..0x27ee34`):
  - `persist.bluetooth.leaudio.toggle_visible` (`product/etc/build.prop:74`, `false`) **OR** `ro.bluetooth.leaudio.le_audio_connection_by_default` (`product/etc/build.prop:83`, `false`)를 평가한다. Phase 2의 `le-profiles.patch`는 두 줄을 그대로 두므로 LE Audio 프로필이 켜져도 기기 상세 화면의 LE Audio 토글이 숨겨진다.
- `BluetoothGoogle.apk!classes.dex`의 `Config`(`0x199614`): `ro.bluetooth.leaudio_switcher.supported` (`product/etc/build.prop:84`, `false`)가 `device/google/desktop/common/bluetooth/bluetooth.prop`의 `?=true`를 덮어써 개발자 옵션 LE Audio 스위처도 막힌다.
- `03-bt-leaudio-ui-toggle.patch`는 `persist.bluetooth.leaudio.toggle_visible=true`와 `ro.bluetooth.leaudio_switcher.supported=true`를 켜고 `le_audio_connection_by_default=false`는 유지한다. 듀얼모드 헤드폰은 기본 A2DP(AAC/aptX/aptX HD/LDAC)로 안정 연결되면서 사용자가 원할 때 기기별 LE Audio 토글을 켤 수 있다. (참고: `persist.bluetooth.leaudio.bypass_allow_list=true`는 이미 R2 `/system_ext/etc/build.prop:40`에 설정돼 있다.)
- **변경 보류한 BT 항목**:
  - `bluetooth.hfp.swb.supported=false`(`system/build.prop:168`), `bluetooth.core.le_audio.codec_extension_aidl.enabled=false`(`product/etc/build.prop:72`): `libbluetooth_jni.so` 기본값(`mov w1, wzr`) 자체가 `false`이며 순정 059 ROW도 설정하지 않는다. QTI aptX Voice(`bluetooth.hfp.codec_aptx_voice.enabled=true`)는 이미 `system_ext/etc/build.prop:35`에 켜져 있다.
  - `bluetooth.device.class_of_device=0,1,12`(`product/etc/build.prop:162`, Computer/Laptop): 데스크톱/태블릿 폼팩터에 부합하며, 프로파일 등록 시 서비스 비트가 동적 반영되므로 유지한다.

### 2.4 쿼드 스피커, Dolby Atmos, 오디오 정책·오프로드, 마이크 HAL

- **쿼드 스피커 & 벤더 HAL**: `vendor.img`의 오디오 정책·PAL·믹서·ACDB·Dolby 바이트가 순정 059와 100% 일치한다.
  - `resourcemanager_pineapple_mtp.xml:738-743`: `PAL_DEVICE_OUT_SPEAKER` → `TDM-LPAIF-RX-SECONDARY`, `max_channels=4`, `channels=4`, 48 kHz / 32-bit.
  - `mixer_paths_pineapple_mtp.xml:339-420`: 4채널 Awinic AW882xx 스마트 앰프(`aw_dev_0..3_switch`, `/vendor/firmware/aw882xx_acf.bin`, `/vendor/bin/aw882xx_cali`).
- **`audio_effects.xml` 탐색 및 Dolby Atmos**:
  - R2 `/system/lib64/libeffectsconfig.so`가 `ro.boot.product.vendor.sku`를 읽어 `/vendor/etc/audio/sku_pineapple/audio_effects.xml`을 우선 로드한다(`/system/etc/audio_effects.xml`은 순정과 바이트 동일).
  - 벤더에 `vendor.dolby.hardware.dms@2.0-service`(`dms-hal-2-0`), `dax-default.xml`(기본 프로필 0 `Dynamic`: speaker dialog enhancer·volume leveler·graphic EQ·virtual bass 활성), `libswdap.so`, `libdlbvol.so`, `libswspatializer.so`, `ro.audio.spatializer_enabled=true`가 모두 남아 있다.
  - R2 `/system_ext/bin/hw/android.hardware.audio.parameter_parser.android-desktop`은 AIDL `IHalAdapterVendorExtension` 패스스루 서비스이며, TB710FU의 HIDL 7.1 오디오 HAL(`android.hardware.audio@7.1`)과 직접 충돌하지 않는다.
- **오프로드**: R2 `/system/lib64/libaudiopolicymanagerdefault.so`의 `AudioPolicyManager::isOffloadPossible`(`0x8a464`)가 `audio.offload.min.duration.secs`를 실소비하며 미설정 시 AOSP 기본 60초를 쓴다. `04-audio-offload-row-tuning.patch`로 순정 ROW 값(`30`)을 복원한다. 반면 순정 `product/etc/build.prop`의 `audio.sys.{noisy.broadcast.delay,mute.latency.factor,routing.latency}`는 R2 `services.jar`에서 참조가 없어 추가하지 않았다.
- **마이크 HAL & Unprocessed**:
  - 벤더 `resourcemanager_pineapple_mtp.xml`에 `PAL_DEVICE_IN_{HANDSET,SPEAKER}_MIC`(`CODEC_DMA-LPAIF_RXTX-TX-3`, `amic1`+`amic3`, `TX_DEC0/2=84`, `ADC1/2=12`, `dual-mic`/`quad-mic`/`unprocessed-hdr-mic-*`)과 Fluence ECNS(`vendor.audio.feature.fluence.enable=true`, `dynamic_ecns=true`) 및 `audio_effects.xml` `voice_communication` (`aec`, `ns`)이 모두 유지된다.
  - 단, R2 `/product/overlay/FrameworksResCommon_Sys.apk` (priority `100`)가 `config_supportAudioSourceUnprocessed=false`(순정 ROW는 `true`)로 덮어쓴다. `rro-audio-hdmi/` RRO(priority `998`)가 이를 `true`로 복원한다.
  - 참고: R2 `framework-res.apk`의 `config_safe_media_volume_usb_mB`는 `-3700`(순정 ROW `-1800`)으로 USB-C DAC 초기 안전 음량 한도가 더 낮게 잡혀 있다.

### 2.5 USB-C DisplayPort / HDMI 오디오 (`config_deprioritizeHdmiAudioDefault`)

R2 `/system/framework/services.jar!classes.dex`의 `AudioService.onInitRoutingStrategyDefault()`(`0x4e76d4..0x4e7760`) 디어셈블리 결과:

```java
boolean deprioritizeHdmi = mContext.getResources().getBoolean(0x01110147 /* config_deprioritizeHdmiAudioDefault */);
if (!isPlatformTelevision() && deprioritizeHdmi) {
    AudioDeviceAttributes hdmiAda = new AudioDeviceAttributes(1024 /* AUDIO_DEVICE_OUT_AUX_DIGITAL */, "");
    AudioProductStrategy mediaAps = AudioProductStrategy.getAudioProductStrategyForAudioAttributes(
        new AudioAttributes.Builder().setUsage(USAGE_MEDIA).build(), true);
    if (mediaAps != null) {
        mDeviceBroker.setDeviceAsNonDefaultForStrategySync(mediaAps.getId(), hdmiAda);
    }
}
```

- R2 `framework-res.apk`는 `config_deprioritizeHdmiAudioDefault=true`이므로 부팅 시 `OUT_AUX_DIGITAL`(USB-C DP/HDMI)을 미디어 비기본 출력으로 등록한다.
- 결과:
  - **R2 기본값 (`true`)**: 스피커 없는 모니터에 연결해도 소리가 태블릿 쿼드 스피커에 유지되며, 외부 모니터/TV 스피커로 보내려면 빠른 설정 데스크톱 오디오 타일(`config_enableDesktopAudioTileDetailsView=true`)이나 `cmd audio set-preferred-output-device`로 수동 전환해야 한다.
  - **선택 RRO 적용 (`false`)**: 순정 059 ROW처럼 USB-C DP/HDMI 연결 즉시 미디어 오디오가 외부 디스플레이로 자동 전환된다.
- 시스템 속성 우회 경로가 없으므로 R2 자체 정적 RRO(`GooglebookPortMainUser.apk`, priority `999`)와 동일한 형식의 선택적 RRO 소스(`patches/tb710fu/opt/audio-bt/rro-audio-hdmi/`, priority `998`)를 제공한다.

---

## 3. 패치 Diff 전문

### `01-bt-msft-qcom-fix.patch`
```diff
--- a/product/etc/build.prop
+++ b/product/etc/build.prop
@@ -156,6 +156,4 @@
 bluetooth.core.acl.wakelock_timeout=5000
-# MSFT Extension hardware scanning offload
-bluetooth.core.le.use_msft_hci_ext=true
-# Intel=0xFC1E
-bluetooth.hci.msft_vendor_opcode=64542
+# TB710FU uses Qualcomm WCN7850 (Hamilton), not Intel BT; omit Intel 0xFC1E MSFT opcode.
+bluetooth.core.le.use_msft_hci_ext=false
 # COD: Service=None, Major=Computer, Minor=Laptop
```

### `02-bt-suspend-keep-acl.patch`
```diff
--- a/product/etc/build.prop
+++ b/product/etc/build.prop
@@ -150,6 +150,6 @@
 # Bluetooth adapter suspend management
-bluetooth.power.suspend.disconnect_acl.enabled=true
-bluetooth.power.suspend.scan_mode_none.enabled=true
-bluetooth.power.suspend.stop_le_scan.enabled=true
-bluetooth.power.suspend.pause_advertisement.enabled=true
+bluetooth.power.suspend.disconnect_acl.enabled=false
+bluetooth.power.suspend.scan_mode_none.enabled=false
+bluetooth.power.suspend.stop_le_scan.enabled=false
+bluetooth.power.suspend.pause_advertisement.enabled=false
 # Sysprop: Bluetooth wakelock timeout at resume
```

### `03-bt-leaudio-ui-toggle.patch` (Phase 2 `le-profiles.patch` 이후 적층)
```diff
--- a/product/etc/build.prop
+++ b/product/etc/build.prop
@@ -73,5 +73,5 @@
 # Let Lenovo vendor properties select LE Audio profiles. Keep offload separate.
-persist.bluetooth.leaudio.toggle_visible=false
+persist.bluetooth.leaudio.toggle_visible=true
 ro.bluetooth.leaudio.le_audio_connection_by_default=false
-ro.bluetooth.leaudio_switcher.supported=false
+ro.bluetooth.leaudio_switcher.supported=true
 ####################################
```

### `04-audio-offload-row-tuning.patch`
```diff
--- a/product/etc/build.prop
+++ b/product/etc/build.prop
@@ -208,2 +208,4 @@
 ro.audio.dras.audioflinger_input_realtime_priority=1
+# TB710FU ROW parity: allow ADSP compressed audio offload for tracks >= 30s (AOSP default 60s).
+audio.offload.min.duration.secs=30
 ro.postinstall.fstab.prefix=/product
```

### `rro-audio-hdmi/res/values/config.xml` (선택적 정적 RRO)
```xml
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <bool name="config_deprioritizeHdmiAudioDefault">false</bool>
    <bool name="config_supportAudioSourceUnprocessed">true</bool>
</resources>
```

---

## 4. ADB 실기기 검증 체크리스트

### A. Bluetooth MSFT HCI & 절전 ACL 유지
```sh
# 1) 적용된 BT 속성 확인
adb shell getprop | grep -E "bluetooth\.(hci\.msft|core\.le\.use_msft|power\.suspend|a2dp\.source|profile\.bap)|leaudio"

# 2) BT 재기동 직후 Intel 0xFC1E 오류 부재 확인
adb logcat -d -s bt_gd_hci bt_hci | grep -iE "msft|fc1e|fd70"
# 기대: "MSFT extension is not supported." 출력, "MSFT opcode 0xfc1e" 및 "MSFT Read supported features failed" 0건

# 3) AdapterSuspend 비활성화 확인
adb shell dumpsys bluetooth_manager | grep -iE "AdapterSuspend|Suspend Events|Disconnect profiles"
# 기대: AdapterSuspend 섹션 미생성, 화면 끄기/10분 대기 후에도 Tab Pen Pro BLE(17ef:61a1)·BT 이어폰·BT 키보드 ACL 유지
```

### B. Bluetooth A2DP 코덱 & LE Audio UI 토글
```sh
# 1) 연결된 A2DP 헤드폰 협상 코덱 및 오프로드 상태 확인
adb shell dumpsys bluetooth_manager | grep -iE "A2dpCodec|current codec|a2dp_offload|LeAudioService"

# 2) 설정 > 연결된 기기 > 기기 상세에서 "LE Audio" 토글 표시 및 개발자 옵션 LE Audio 스위처 노출 확인
adb shell getprop persist.bluetooth.leaudio.toggle_visible
adb shell getprop ro.bluetooth.leaudio_switcher.supported
# 주의: 기존 /data 에 persist.bluetooth.leaudio.toggle_visible=false 가 캐시되어 있다면:
# adb shell setprop persist.bluetooth.leaudio.toggle_visible true
```

### C. 쿼드 스피커, Dolby 효과, 오프로드, 마이크
```sh
# 1) 벤더 audio_effects.xml 및 Dolby DMS/DAP/Spatializer 로드 확인
adb shell getprop ro.boot.product.vendor.sku
adb shell getprop init.svc.dms-hal-2-0
adb shell dumpsys media.audio_flinger | grep -iE "dap|dlb_|spatializer|offload|aw_dev|TDM-LPAIF"

# 2) 오프로드 임계값 및 Unprocessed 마이크 속성 확인
adb shell getprop audio.offload.min.duration.secs
adb shell dumpsys audio | grep -iE "UNPROCESSED|spatializer|Strategy|NonDefault"

# 3) 4채널 스피커·듀얼/쿼드 마이크 실청취/녹음
# - 좌/우 스테레오 및 상/하 쿼드 스피커 출력 균형(가로/세로 회전 포함)
# - 음성 녹음기 및 WebRTC/화상회의 통화 시 마이크 음량·AEC/NS 에코 제거 확인
```

### D. USB-C DisplayPort / HDMI 오디오
```sh
# 1) USB-C DP 모니터/TV 연결 상태에서 오디오 출력 장치 목록 및 현재 출력 확인
adb shell cmd audio get-connected-output-devices
adb shell cmd audio get-current-output-device
adb shell dumpsys audio | grep -iE "AUX_DIGITAL|HDMI|NonDefault|display-port"

# 2) RRO 미적용 시 수동 전환 확인: 빠른 설정 오디오 타일에서 HDMI/DP 선택 또는:
adb shell cmd audio get-supported-output-devices

# 3) RRO 적용 시: org.googlebook.port.tb710fu.audio 활성 확인 및 DP/HDMI 플러그인 즉시 자동 전환 확인
adb shell cmd overlay list android | grep tb710fu
```
