# TB710FU Googlebook OS: 설정 앱 → 개발자 옵션 진입 크래시 원인 분석 및 패치

작성 기준일: 2026-12-25. R2 릴리스 이미지(`alpha1-r2-device`)의 `SettingsGoogle.apk` DEX 바이트코드,
`plat_sepolicy.cil`/`system_ext_sepolicy.cil`/`vendor_sepolicy.cil`, 모든 파티션의 `build.prop`,
`init/*.rc`, 그리고 실기기 TB710FU 라이브 크래시 로그캣을 대조해 검증했습니다.

---

## 1. 결론 (요약)

1. **확정 근본 원인 (`ro.debuggable=1` vs `user` SELinux 정책 불일치)**
   - R2는 `user`/`release-keys` 빌드(`/system/build.prop:72`에 `ro.debuggable=0`, `plat_sepolicy.cil`도 `user` 정책, `logcatd.rc` 미포함)인데, `/system_ext/etc/build.prop:51` 말미에 진단용으로 `ro.debuggable=1`이 덮어씌워져 있습니다.
   - `SettingsGoogle.apk`의 `AbstractLogpersistPreferenceController.isAvailable()`이 **오직 `ro.debuggable == "1"`만** 검사해 활성화되면서, 개발자 옵션 진입 즉시 `system_app`이 `logpersistd_logging_prop` 속성 쓰기를 시도하다가 SELinux enforcing 거부(`avc: denied { set }`)로 `RuntimeException`을 던지고 설정 앱이 즉시 종료됩니다.
2. **권장 패치 (1순위): [`patches/tb710fu/opt/settings-crash/disable-debuggable-prop.patch`](../patches/tb710fu/opt/settings-crash/disable-debuggable-prop.patch)**
   - `/system_ext/etc/build.prop`에서 `ro.debuggable=1`을 제거해 `/system/build.prop`의 `ro.debuggable=0`으로 복원합니다.
   - 크래시 A·B를 모두 근본 제거하고, R2가 이미 탑재한 `gb-adb-boot-debug.rc`(`ro.debuggable=0 && ro.adb.secure=1` 조건)를 정상 동작시켜 일반 USB 디버깅(`adb`)에 **회귀가 없으며**, Linux Terminal·AVF·virglrenderer도 전혀 영향받지 않습니다. 추가로 `play-certification.py`의 `ro.debuggable=1` 하드닝 실패까지 함께 해소됩니다.
3. **대안 패치 (2순위, 특수 목적 전용): [`patches/tb710fu/opt/settings-crash/fallback-selinux-logpersist.patch`](../patches/tb710fu/opt/settings-crash/fallback-selinux-logpersist.patch)**
   - 오너 계측(`TerminalProbe` / `debug.gb.vm_compact`)을 위해 `ro.debuggable=1`을 의도적으로 유지해야 할 때만 사용합니다. `secilc` 전체 정책 검증 결과 신규 `neverallow` 위반은 **0건**입니다.

---

## 2. 실기기 크래시 스택 트레이스 ↔ R2 `SettingsGoogle.apk` DEX 대조

실기기 TB710FU에서 포착된 두 크래시는 모두 `SettingsGoogle.apk!classes2.dex`의 `AbstractLogpersistPreferenceController` 한 클래스에서 발생합니다.

| 구분 | 실기기 예외 및 SELinux AVC | R2 `SettingsGoogle.apk` DEX 검증 위치 |
| --- | --- | --- |
| **Crash A** (PID 7652) | `RuntimeException: failed to set system property "logd.logpersistd" to "clear"`<br>`avc: denied { set } for property=logd.logpersistd scontext=u:r:system_app:s0 tcontext=u:object_r:logpersistd_logging_prop:s0` | `classes2.dex @ 0x3e5510`<br>`LogPersistPreferenceController.updateState()` → `AbstractLogpersistPreferenceController.updateLogpersistValues()` → `index == 0 && !mLogpersistCleared` 분기에서 `SystemProperties.set("logd.logpersistd", "clear")` 호출 |
| **Crash B** (PID 24182) | `RuntimeException: failed to set system property "persist.logd.logpersistd.buffer" to ""`<br>`avc: denied { set } for property=persist.logd.logpersistd.buffer scontext=u:r:system_app:s0 tcontext=u:object_r:logpersistd_logging_prop:s0` | `classes2.dex @ 0x3e5318`<br>`LogdSizePreferenceController.updateState()` → `LocalBroadcastManager`로 `LOGD_SIZE_UPDATED` 송신 → `AbstractLogpersistPreferenceController.mReceiver` → `onLogdSizeSettingUpdate()`(`logd.logpersistd.enable != "true"`) → `writeLogpersistOption(null, true)` → `setLogpersistOff(true)` → `SystemProperties.set("persist.logd.logpersistd.buffer", "")` 호출 |

### `AbstractLogpersistPreferenceController.isAvailable()` 바이트코드 (`classes2.dex @ 0x3e512c`)

```java
// 0x3e513c: const-string v1, "ro.debuggable"
// 0x3e5140: const-string v0, "0"
// 0x3e5144: invoke-static {v1, v0}, SystemProperties.get(String, String)
// 0x3e514c: const-string v0, "1"
// 0x3e5150: invoke-static {v1, v0}, TextUtils.equals(CharSequence, CharSequence)
public boolean isAvailable() {
    return TextUtils.equals(SystemProperties.get("ro.debuggable", "0"), "1");
}
```

- `ro.debuggable=0`이 되면 `isAvailable()`이 `false`를 반환합니다.
  - 생성자(`<init>`, `0x3e51d8`)가 `lifecycle.addObserver(this)`를 건너뛰므로 `mReceiver`가 등록되지 않아 **Crash B 경로가 원천 차단**됩니다.
  - `displayPreference()`(`0x3e5206`)가 `mLogpersist`를 `null`로 두므로 `updateLogpersistValues()`가 첫 분기(`if (mLogpersist == null) return;`)에서 즉시 복귀해 **Crash A 경로도 원천 차단**됩니다.
- **중요**: `isAvailable()`은 어떤 리소스 오버레이(`bool/config_*`), `ro.logd.size`, `logd.logpersistd.enable`도 보지 않습니다. 따라서 RRO 오버레이나 `ro.logd.size` 조정으로는 이 크래시를 막을 수 없습니다.

### 파티션별 `ro.debuggable` 및 SELinux 정책 근거

- `/system/build.prop:72`: `ro.debuggable=0` (`ro.build.type=user`, `ro.build.tags=release-keys`, `ro.secure=1`, `ro.adb.secure=1`)
- `/product/etc/build.prop`, `/vendor/build.prop`, `init_boot` ramdisk, `boot`/`vendor_boot` cmdline: `ro.debuggable` 미지정 (`user`/`release-keys`)
- `/system_ext/etc/build.prop:50-51` (SHA-256 `68dd19cbc606f041a7ca906ff95948a25b77d1dc1d0d048e8702a0e16162b3c9`):
  ```ini
  # end of file

  # Preserve existing TB710FU diagnostic boot integration.
  ro.debuggable=1
  ```
- `/system/etc/selinux/plat_property_contexts:79-80`:
  - `persist.logd.logpersistd` → `u:object_r:logpersistd_logging_prop:s0`
  - `logd.logpersistd` → `u:object_r:logpersistd_logging_prop:s0`
- `/system/etc/selinux/plat_sepolicy.cil`: `user` 빌드 정책이므로 `system_app`에 `logpersistd_logging_prop` 쓰기(`property_service (set)`) 허용 규칙이 전혀 없고, `/system/etc/init/logcatd.rc`도 존재하지 않습니다.

---

## 3. 기타 개발자 옵션 컨트롤러 전수 감사 (연쇄 크래시 여부)

`SettingsGoogle.apk`의 `classes.dex`~`classes4.dex`에서 `com.android.settings.development.*` 및 `com.android.settingslib.development.*`의 **모든** `SystemProperties.set(...)` 호출(총 44개 속성)과 주요 컨트롤러를 `plat_property_contexts`·`plat_sepolicy.cil`·`system_ext_sepolicy.cil`·`product_sepolicy.cil`에 대조했습니다.

| 점검 항목 | 감사 결과 | 비고 |
| --- | --- | --- |
| `logpersistd_logging_prop` 4개 속성 (`logd.logpersistd*`, `persist.logd.logpersistd*`) | **DENIED (유일한 진입 시 크래시 원인)** | `ro.debuggable=1`일 때 진입 즉시 쓰기 시도 |
| Bluetooth A2DP / LE Audio / Offload / Snoop 컨트롤러 (Phase-2 `product/etc/build.prop` 변경 포함) | **전부 OK** | `bluetooth_a2dp_offload_prop`, `bluetooth_prop`, `bluetooth_lea_prop`, `log_tag_prop` 모두 `system_app` 쓰기 허용 |
| `LogdSizePreferenceController` (`persist.logd.size`, `ctl.start`, `persist.log.tag`) | **전부 OK** | `logd_prop`, `ctl_default_prop`, `log_tag_prop` 허용 |
| HWUI / Debug / USB AOA / MTE / NFC / Transcode / Radio 컨트롤러 (30여 개) | **전부 OK** | `debug_prop`, `system_prop`, `usb_userspace_aoa_disable_prop`, `arm64_memtag_prop`, `nfc_prop`, `radio_control_prop` 허용 |
| `CameraLaserSensorPreferenceController` (`persist.camera.stats.disablehaf`) | **안전 (진입 크래시 없음)** | `isAvailable()` 리소스 게이트 + 사용자가 토글할 때(`onPreferenceChange`)만 쓰기 |
| `OemUnlockPreferenceController` | **안전** | `/vendor/build.prop:162,185`에 `ro.oem_unlock_supported=1`, `ro.frp.pst=/dev/block/bootdevice/by-name/frp` 존재 |
| `LinuxTerminalPreferenceController` / `EnableLinuxTerminalPreferenceController` | **안전 (`ro.debuggable` 비의존)** | `com.android.virtualization.terminal.ENABLED_BY_DEFAULT` 및 패키지 존재 여부만 확인 |
| 기타 `Build.IS_DEBUGGABLE` 게이트 컨트롤러 5종 (`AutomaticSystemServerHeapDump`, `SystemServerHeapDump`, `NotificationChannelWarnings`, `FeatureFlags`, `SnoopLog` 기본값) | **안전** | `ro.debuggable=0` 시 정상 `user` 빌드 동작으로 깔끔히 숨김/기본값 적용 |

---

## 4. 해결 방안 비교 및 순위

### 1순위 (권장): `/system_ext/etc/build.prop`에서 `ro.debuggable=1` 제거 (`ro.debuggable=0` 복원)

- **패치 파일**: [`patches/tb710fu/opt/settings-crash/disable-debuggable-prop.patch`](../patches/tb710fu/opt/settings-crash/disable-debuggable-prop.patch)
- **동작**: `# end of file` 뒤에 붙은 `ro.debuggable=1` 3줄을 삭제해 `/system/build.prop:72`의 `ro.debuggable=0`이 그대로 적용되게 합니다.
- **회귀 여부 전수 검증**:
  - **일반 USB 디버깅 (`adb`)**: **정상 작동 (오히려 의도된 경로 활성화)**. `/system_ext/etc/init/gb-adb-boot-debug.rc`의 3개 부팅 트리거가 모두 `property:ro.adb.secure=1 && property:ro.debuggable=0` 조건으로 작성되어 있어, `ro.debuggable=0`에서 정상 인증 기반 `adbd`가 부팅 시 및 설정 토글로 안정 작동합니다.
  - **`adb root`**: **회귀 없음**. R2의 `plat_sepolicy.cil`은 `user` 정책이라 `(allow adbd su ...)` 규칙 자체가 없어 `ro.debuggable=1` 상태에서도 `su` 전환이 불가했습니다.
  - **Linux Terminal / AVF / virglrenderer / `gb-boot-logger` / `gb-terminal-mount`**: **영향 없음**. `gb-terminal-irq-early-mount.rc`, `gb-terminal-mount.rc`, `gb-boot-logger.rc`, `gb-vm-runtime-diagnostics.rc`, `gb-tb710fu-gsc-capability.rc`, `gb-tb710fu-timberslide-capability.rc`, `gb-hidl-client-compat.rc`, `crosvm_runtime_adapter`, `terminal_mount_worker` 모두 `ro.debuggable`에 의존하지 않습니다.
  - **영향받는 개발자 전용 훅 (일반 사용·부팅 무관)**:
    1. `gb-terminal-memory-diagnostics.rc:28` (`debug.gb.vm_compact=1 && ro.debuggable=1`) — 수동 메모리 컴팩션 실험 전용.
    2. `gb-terminal-owner-diagnostics.rc` (`debug.gb.terminal_prepare=1`) — 별도 설치 `org.googlebook.port.terminalprobe` 계측 APK 전용.
    3. AOSP `init.rc` 디버그 전용 훅(`iostat_enable`, `/data/misc/{trace,wmtrace,a11ytrace}` 0777 chmod, 시리얼 `console` 서비스).
  - **부가 이점**: `scripts/play-certification.py:310`에서 `fail`로 지적하는 `ro.debuggable=1` 하드닝 실패를 동시에 해소합니다.

### 2순위 (대안, 특수 목적 전용): `system_ext_sepolicy.cil`에 `logpersistd_logging_prop` 쓰기 허용 추가

- **패치 파일**: [`patches/tb710fu/opt/settings-crash/fallback-selinux-logpersist.patch`](../patches/tb710fu/opt/settings-crash/fallback-selinux-logpersist.patch)
- **규칙**: `(allow system_app logpersistd_logging_prop (property_service (set)))`
- **`secilc` 검증 결과**: R2 전체 CIL(`plat_sepolicy.cil`, `34.0.cil`, `34.0.compat.cil`, `system_ext_sepolicy.cil`, `product_sepolicy.cil`, `plat_pub_versioned.cil`, `vendor_sepolicy.cil`)에 `secilc -m -M true -G -c 30`으로 `neverallow` 검사를 실행한 결과 기준선 대비 **신규 `neverallow` 위반 0건**, `-N` 런타임 컴파일 `exit 0` 확인. (`/vendor/etc/selinux`에 `precompiled_sepolicy`가 없으므로 부팅 시 `init`이 CIL을 직접 컴파일합니다.)
- **비권장 사유**: `ro.debuggable=1`이 유지되어 Play Integrity 하드닝 실패가 남고, `gb-adb-boot-debug.rc`가 비활성 상태로 남으며, `logcatd.rc`가 없는 `user` 빌드에서 작동하지 않는 "영구 로그 저장" 메뉴가 노출됩니다. **1순위 패치와 동시에 적용하지 마십시오.**

### 3순위 (기각): RRO 오버레이 / `ro.logd.size` 조정

- `AbstractLogpersistPreferenceController.isAvailable()`이 오직 `ro.debuggable == "1"`만 확인하므로 RRO나 `ro.logd.size`로는 우회 불가능합니다.

---

## 5. 적용 후 실기기 확인 체크리스트

`system_ext.img` 리팩(1순위 패치 적용) 및 플래시 후 아래 항목만 확인하면 완료됩니다.

```sh
adb shell getprop ro.debuggable          # 기대값: 0
adb shell getprop ro.adb.secure          # 기대값: 1
adb shell getprop persist.sys.usb.config # 기대값: adb (또는 mtp,adb 등)
adb logcat -c
# 기기에서 설정 → 시스템 → 개발자 옵션 진입 후:
adb logcat -d -b crash                   # 크래시 없음 확인
adb logcat -d | grep -i logpersistd      # avc denied 없음 확인
```
