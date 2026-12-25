# TB710FU Audio & Bluetooth Polish (`opt/audio-bt`)

대상: Googlebook OS Alpha 1 R2 (`googlebookos-tb710fu-alpha1-r2-device-20261021`) vs Lenovo ROW 출고 이미지 (`TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327`).
상세 분석 근거, 디어셈블리 증거, ADB 실기기 검증 체크리스트는 [`docs/opt-audio-bt.md`](../../../../docs/opt-audio-bt.md)에 정리했다.

## 구성 파일

| 파일 | 대상 | Phase 2 BT 패치 호환성 | 목적 |
| --- | --- | --- | --- |
| [`01-bt-msft-qcom-fix.patch`](01-bt-msft-qcom-fix.patch) | `/product/etc/build.prop` | 단독/병합 순서 무관 | Dell/Intel용 `bluetooth.hci.msft_vendor_opcode=64542` (`0xFC1E`) 제거 — Qualcomm WCN7850(Hamilton)에서 매 BT 기동 시 잘못된 `0xFC1E` HCI 명령 전송 차단 |
| [`02-bt-suspend-keep-acl.patch`](02-bt-suspend-keep-acl.patch) | `/product/etc/build.prop` | 단독/병합 순서 무관 | 노트북 S3/S0ix용 `bluetooth.power.suspend.*` 4개 비활성화 — 화면 꺼짐/절전 시 `AdapterSuspend`가 BLE Tab Pen Pro(`17ef:61a1`)·BT 이어폰·BT 키보드 ACL을 강제 해제하는 동작 차단 (순정 ROW 일치) |
| [`03-bt-leaudio-ui-toggle.patch`](03-bt-leaudio-ui-toggle.patch) | `/product/etc/build.prop` | **Phase 2 `le-profiles.patch` 적용 후** 적층 | `persist.bluetooth.leaudio.toggle_visible=true` 및 `ro.bluetooth.leaudio_switcher.supported=true` 활성화 — `SettingsGoogle.apk` 기기별 LE Audio 토글 및 개발자 옵션 스위처 노출 (`le_audio_connection_by_default=false` 유지) |
| [`04-audio-offload-row-tuning.patch`](04-audio-offload-row-tuning.patch) | `/product/etc/build.prop` | 단독/병합 순서 무관 | 순정 ROW의 `audio.offload.min.duration.secs=30` 복원 (`libaudiopolicymanagerdefault.so` 실소비 확인, AOSP 기본 60초 → 30초) |
| [`rro-audio-hdmi/`](rro-audio-hdmi/) | 선택적 정적 RRO (`/product/overlay/`) | 독립 | `config_deprioritizeHdmiAudioDefault=false`(USB-C DP/HDMI 연결 시 자동 오디오 전환) 및 `config_supportAudioSourceUnprocessed=true`(순정 ROW 일치) 정적 RRO 소스 + 빌드 스크립트 |

## 적용 검증

기준 R2 `/product/etc/build.prop` SHA-256: `0688ac46882f7d9fc7e0004b68530c5b88405cc9c52e95e3ead61c4720d5c841`.

```sh
# 1) Phase 2 BT 패치(a2dp, le-profiles, le-offload) + N8 전체 적층 검사
git apply --no-index \
  patches/tb710fu/peripherals/bluetooth/a2dp.patch \
  patches/tb710fu/peripherals/bluetooth/le-profiles.patch \
  patches/tb710fu/peripherals/bluetooth/le-offload.patch \
  patches/tb710fu/opt/audio-bt/01-bt-msft-qcom-fix.patch \
  patches/tb710fu/opt/audio-bt/02-bt-suspend-keep-acl.patch \
  patches/tb710fu/opt/audio-bt/03-bt-leaudio-ui-toggle.patch \
  patches/tb710fu/opt/audio-bt/04-audio-offload-row-tuning.patch

# 2) 선택적 RRO 빌드 (R2 /system/framework/framework-res.apk 기준)
patches/tb710fu/opt/audio-bt/rro-audio-hdmi/build-rro.sh \
  --framework-res /path/to/r2/system/framework/framework-res.apk \
  --out /tmp/GooglebookPortTb710fuAudioOverlay.apk \
  --key /path/to/testkey.pk8 --cert /path/to/testkey.x509.pem
```

- Phase 2 BT 3종 + `oobe-offline.patch` + `landscape-boot.patch` + 본 디렉터리 `01..04` 전체 정적용 및 역적용 시 원본 SHA-256으로 바이트 단위 복원 검증 완료.
- `01`, `02`, `04`는 수정 없는 R2 `/product/etc/build.prop`에도 단독 정적용/역적용 검증 완료.
- `rro-audio-hdmi`는 R2 `framework-res.apk` (SDK 37) 대상으로 `aapt2` 컴파일/링크 검증 완료 (바이너리 APK·서명 키 미포함).
