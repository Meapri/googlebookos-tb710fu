# TB710FU (SM8650Q) 전력 · 스케줄러 · 발열 · 절전 최적화 분석

2026-12-25 · R2 배포본(`googlebookos-tb710fu-alpha1-r2-device-20261021`)과 순정 059 ROW(`TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327.7z`)를 직접 추출·대조하고, Phase-2 실기기에서 관측된 과열·크래시 루프·GPU 프레임 드랍 로그의 근본 원인을 규명했다. 적용 테스트를 마친 패치는 [patches/tb710fu/opt/power/](../patches/tb710fu/opt/power/README.md)에 있다.

---

## 1. 실기기 발열(50.8°C · SEVERE) 및 프레임 드랍 근본 원인 요약

Phase-2 실기기에서 관측된 현상은 단일 원인이 아니라 **세 가지 결함이 연쇄적으로 열 피드백 루프를 형성**한 결과다.

1. **R1 지문 잔재로 인한 치명적 백그라운드 크래시 루프 (P0)**
   - R2 `/system_ext`에는 `lseek: 1`을 추가한 seccomp 정책(`/system_ext/gb-vendor-seccomp/{qesdksec,qsap_qapeservice}.policy`), SELinux 규칙 `(allow init vendor_configs_file (file (mounton)))`, 그리고 stock `IQesdSys` 호스트(`/system_ext/bin/gb-qesdsys` + `gb-qesdsys-host.jar`)가 **이미 포함**되어 있다.
   - 그러나 실행 트리거 3곳이 모두 **R1 빌드 지문(`CL3B.260622.273.R1/16471258`)**을 하드코딩한 채 R2(`CL3B.260622.276.R2/16560795`)로 배포되어 **단 한 번도 실행되지 않았다**:
     - `/system_ext/etc/init/gb-tb710fu-vendor-seccomp-compat.rc` (lines 3, 8)
     - `/system_ext/etc/init/gb-tb710fu-qesdsys-host.rc` (lines 3, 16)
     - `/system_ext/bin/gb-qesdsys` (line 8 — `QesdSysHost.java:149`가 `Build.FINGERPRINT.equals(args[2])`로 거절)
   - 또한 `gb-tb710fu-vendor-seccomp-compat.rc`는 `sys.boot_completed=1` 시점에 걸려 있어, 부팅 중 `class hal`/`class main`이 먼저 시작되면서 크래시가 누적된다.
   - **실측 결과**: `vendor.qesdk-securitymgr` **146회 SIGSYS 사망** + `vendor.qsap.qapeservice` **15회 SIGSYS 사망**(모두 `lseek` 차단) → `qesdk-secmanager`가 링크하는 `libminkdescriptor.so`/`libminksocket_vendor.so`의 콜백 세션이 매 사망마다 끊기며 **`smcinvoke` 오류 944건**(defunct server / invalid callback) 발생 → 동시에 `gb-qesdsys` 미기동으로 **`qesdk-manager` QESD 대기 경고 144건** 누적.

2. **Wi-Fi 전용 기기에서 셀룰러 IMS 데몬 및 Dell Mica 전용 진단 앱의 잔존 (P0/P1)**
   - `/vendor/bin/init.class_main.sh`는 `ro.baseband=apq`일 때 `vendor.qcrild{,2,3}`만 중지하고, `class main`의 `vendor.imsdaemon`, `vendor.ims-dataservice-daemon`, `vendor.ims_rtp_daemon`, `vendor.ipacm-diag`는 살려 두어 **IWLAN 대기 경고 72건**과 불필요한 wakeup을 유발한다.
   - `/system_ext/priv-app/com.android.desktop.serviceability`는 Dell Mica 벤더의 `VendorServiceabilityService`를 찾다 **2회 크래시**하며, `/product/etc/build.prop:203`의 `persist.vendor.desktop.diagnostics.record.enable=true`가 이를 계속 활성화한다.
   - `/system/etc/init/gscutil.rc:16`은 존재하지 않는 `/dev/tpm0`을 **`wait /dev/tpm0 10`**으로 매 부팅 10초간 블로킹하고, `/system/build.prop:137`의 `trusty.security_vm.enabled=1`은 `ro.boot.hypervisor.protected_vm.supported=""` 조건과 맞물려 `/system_ext/etc/init/desktop-trusty_security_vm_launcher.rc`의 200 MiB Trusty VM 런처를 `on init`에 기동한다.

3. **144 Hz 무제한 + GPU 합성 예산 부족 + `Google Desktop Tips` 연속 렌더링 + 열 히스테리시스 (P1)**
   - R2 `FrameworkDesktopOverlay.apk`는 `config_defaultPeakRefreshRate=1000`, `config_defaultRefreshRate=0`으로 TB710FU 패널 최대 **144 Hz(VSync 주기 6.94 ms)**를 상시 허용한다(순정 059는 `ro.config.lgsi.default_refreshrate=120`, 8.33 ms).
   - `SettingsProviderDesktopOverlay.apk`는 화면 자동 꺼짐(`def_screen_off_timeout`)을 **600,000 ms(10분)**로 잡는다.
   - `Google Desktop Tips`(`com.google.android.desktop.tips`, `/product/priv-app/DesktopTips/DesktopTips.apk`)는 내부 DEX에 **ExoPlayer 575회 참조 + Jetpack Compose `InfiniteTransition` / `Shimmer` / `ProgressIndicator`**를 포함하며, 화면에 열려 있거나 환영 허브로 유지되는 동안 매 VSync마다 프레임을 밀어 넣어 **23,895프레임(60.07% jank, CPU 23%)**을 소모한다. 이 연속 제출 때문에 `ro.surface_flinger.set_idle_timer_ms=1000`이 한 번도 만료되지 못해 144 Hz가 고정되고, `SurfaceFlinger(37%)` + `crtc_commit:200(18%)` + `composer(13%)`가 함께 폭주한다.
   - 게다가 순정 059 `/system/build.prop:270`에 있던 `ro.surface_flinger.supports_background_blur=0`이 R2에서 빠진 반면, R2 `framework-res.apk`는 `config_enableAppLaunchBlur=true`, `config_enableBlurExpansion=true`를 켜고 `FrameworkDesktopOverlay.apk`는 `config_enableSurfaceShadow=true`를 켠다. 또한 `debug.sf.enable_adpf_cpu_hint`와 `debug.sf.enable_layer_caching`이 미설정 상태이고, `/vendor/build.prop:391`의 `debug.sf.earlyGl.sf.duration=5333333`(5.33 ms)은 GPU 클라이언트 합성 시 144 Hz(6.94 ms)는 물론 스로틀링 상태에서도 마감 시간을 맞추기 어렵다.
   - 결과적으로 위 열원이 겹치며 `skin-msm-therm`이 **46.7°C → 최대 50.832°C(Thermal Status 3 SEVERE)**까지 치솟고, `/vendor/etc/thermal-engine_gpu_0.conf`가 Adreno GPU를 스로틀링(`CoolingDevice{mValue=1, mType=3, mName=gpu}`)한다. 스로틀링된 GPU가 5.33 ms 내 합성을 못 끝내면서 **SurfaceFlinger 총 26,616회 중 GPU missed 26,104회(98.1%)**가 발생하고, `thermal-engine_gpu_0.conf`의 해제 임계치(`thresholds 43000 / thresholds_clr 40000`, `45000 / 43000`)와 Thermal HAL 히스테리시스 때문에 **실시간 skin 온도가 42.447°C로 내려와도 Status 3과 GPU 스로틀링이 계속 유지**된다.

---

## 2. R2 vs 순정 059 전력 · 스케줄러 · 열 · 절전 대조

`vendor.img`는 일반 파일 3,332/3,334개가 순정 059와 바이트 단위로 동일하다(차이는 `init.qcom.rc`의 `qti-testscripts`와 `init.qti.ufs.rc`의 UFS 디버그 훅 주석 처리뿐). 핵심 차이는 `system`, `system_ext`, `product`의 정책·오버레이·데몬에 있다.

| 영역 | 순정 059 ROW | Alpha 1 R2 | 분석 및 영향 |
| --- | --- | --- | --- |
| **Power HAL & ADPF** | `/vendor/etc/vintf/manifest/power.xml` (`IPower/default` v4), `/vendor/bin/hw/android.hardware.power-service`, `/vendor/etc/powerhint.xml` (동일) | 동일. 바이너리 심벌에서 `IPowerHintSession` (`createHintSession`, `getHintSessionPreferredRate`, `pause`/`resume`/`sendHint` → `libqti-perfd-client.so`) 구현 확인. | vendor Power HAL은 ADPF 세션을 지원하지만, R2 `system`/`product` `build.prop`에 **`debug.sf.enable_adpf_cpu_hint=1`이 빠져** SurfaceFlinger가 ADPF CPU 힌트를 보내지 않음. |
| **Perf HAL & `perfconfigstore.xml`** | `/vendor/etc/perf/perfboostsconfig.xml` (`pineapple` 104항목: 30~240Hz FPS별 부스트, 1080/1081/1083/1094/1098/1099), `perfconfigstore.xml` (`qape=true`, `qgpe=true`, `qhf=true`, `pfar2=1`), `/system_ext/etc/init/perfservice.rc` 존재 | vendor perf XML 및 `perf2-hal-1-0`, `poweropt-service` 동일. 단, `/system_ext/bin/perfservice`는 R2에 없고, **`qsap_qapeservice`가 `lseek` SIGSYS로 15회 사망**해 QAPE 부스트가 깨짐. | [01-fix-r2-seccomp-compat.patch](../patches/tb710fu/opt/power/01-fix-r2-seccomp-compat.patch)로 `qsap_qapeservice`를 복구해야 QTI QAPE 프레임 부스트가 정상 동작함. |
| **SM8650Q WALT 스케줄러 & `post_boot`** | `init.qti.kernel.rc` → `init.kernel.post_boot.sh` (SoC ID `696`) → `init.kernel.post_boot-pineapple.sh 4` → `init.kernel.post_boot-pineapple_default_2_3_2_1.sh` (2 Silver + 3 Gold + 2 Titanium + 1 Prime) | 완전 동일. `walt` 거버너, `core_ctl` (cpu5/cpu7 활성), `input_boost_freq=1248000` (100ms), `sched_upmigrate=95`, `sched_downmigrate=85`, `sched_fmax_cap=1804800 2707200 2707200 S32_MAX`, `mem_sleep=s2idle`, `qcom_lpm/sleep_disabled=N`. | 커널 스케줄러·LPM·bus_dcvs 설정 자체는 Lenovo 순정 그대로 정상이다. 단, `init.qcom.post_boot.sh`의 `pineapple` 블록은 CDSP `fastrpc_nsp_status`만 확인하며 실제 스케줄러 튜닝은 `kernel-post-boot` 서비스(`init.kernel.post_boot.sh`)가 수행한다. |
| **열 제어 (`thermal-engine` & Thermal HAL)** | `thermal_user_case.conf` 기본 프로필 `0`: `cpu_0`(`rear-tof-therm`: 37~53°C 단계적 클러스터 상한), `gpu_0`(`skin-msm-therm`: 43/45/48/51/54°C → 834/720/629/500/366 MHz, 해제 40/43/45/48/51°C), `battery_0`(`pm8550b-chg-therm` 40/43/43.8°C + `rear-tof-therm` 36~48°C). `android.hardware.thermal-service.qti` AIDL `IThermal/default`. | vendor 열 설정 16/16개 동일. `framework-res.apk`의 `config_shutdownBatteryTemperature`만 590(59°C) → 680(68°C)로 변경. | `thermal-engine_gpu_0.conf`의 43°C 진입 / 40°C 해제 히스테리시스는 하드웨어 보호 설계이므로 **임계치를 인위적으로 높이지 않고** 크래시 루프·144 Hz·GPU 합성 부하라는 **열원 자체를 제거**하는 것이 안전하다. |
| **SurfaceFlinger & 디스플레이 정책** | `supports_background_blur=0`, `default_refreshrate=120`, `set_idle_timer_ms=2000`, `set_touch_timer_ms=2000`. `vendor/build.prop`에 `earlyGl.sf.duration=5333333`, `disable_idle_fps_switch=1`. | `supports_background_blur` 미설정 + `config_enableAppLaunchBlur/BlurExpansion/SurfaceShadow=true`, `config_defaultPeakRefreshRate=1000` (**144 Hz**), `def_screen_off_timeout=600000`, `set_idle_timer_ms=1000`. | R2에서 GPU 블러·그림자·144 Hz가 한꺼번에 열리면서 `earlyGl.sf.duration=5.33 ms`와 충돌 → 26,104 GPU missed frames. [04-sf-adpf-blur-and-diag-tuning.patch](../patches/tb710fu/opt/power/04-sf-adpf-blur-and-diag-tuning.patch) + 런타임 120 Hz 상한으로 해결. |
| **SystemSuspend & Doze** | `config_useAutoSuspend=true`, `GmsConfigOverlayCommon` `config_enableAutoPowerModes=true`, `config_lidControlsSleep=true`, `ro.charger.enable_suspend=1`. | `config_useAutoSuspend=true`. `framework-res.apk` 기본값은 `config_enableAutoPowerModes=false`이나 `FrameworkDesktopOverlay.apk`와 `GoogleConfigOverlay.apk`가 **`true`로 복원** (`config_autoPowerModeUseMotionSensor=false`, `device_idle_quick_doze_delay_to_ms=0`, `config_lidControlsSleep=true`). `ro.charger.enable_suspend` 누락. | Doze 프레임워크 자체는 활성화되어 있다. 깊은 절전(`s2idle` + `qcom_lpm`) 진입을 가로막는 주범은 크래시 루프(`qesdk-securitymgr`/`qsap`/`qesdk-mgr`), 10분 화면 타임아웃, `DesktopTips` 연속 렌더링, `update_engine`, BT suspend ACL 설정이다. `ro.charger.enable_suspend=1`은 04 패치에서 복원한다. |

---

## 3. R2 백그라운드 데몬 전수 감사 (Noisy / Crashing Daemon Audit)

| 데몬 / 패키지 | 정의 위치 (R2) | 현재 상태 (R2) | 실기기 영향 / 진단 | 조치 |
| --- | --- | --- | --- | --- |
| **`vendor.qesdk-securitymgr`** | `/vendor/etc/init/qesdk-secmanager.rc` + `/system_ext/etc/init/gb-tb710fu-vendor-seccomp-compat.rc` | `class hal` 상시 실행. R1 지문 불일치로 `lseek: 1` 정책 미마운트. | **치명적(P0)**: **146회 SIGSYS 사망** + MINK/TrustZone 콜백 단절로 **`smcinvoke` 오류 944건** 유발. | **[01 패치](../patches/tb710fu/opt/power/01-fix-r2-seccomp-compat.patch)**: R2 지문 수정 + `on post-fs` 사전 bind-mount. |
| **`vendor.qsap.qapeservice`** | `/vendor/etc/init/vendor.qsap.qapeservice.rc` + `gb-tb710fu-vendor-seccomp-compat.rc` | `class main` 상시 실행. 동일 원인으로 `lseek: 1` 정책 미마운트. | **치명적(P0)**: **15회 SIGSYS 사망**, QAPE 프레임 부스트 불능. | **[01 패치](../patches/tb710fu/opt/power/01-fix-r2-seccomp-compat.patch)**로 동일 해결. |
| **`gb-qesdsys` / `vendor.qesdk-mgr`** | `/system_ext/etc/init/gb-tb710fu-qesdsys-host.rc`, `/system_ext/bin/gb-qesdsys` | R1 지문(`273.R1/16471258`) 불일치로 미기동. | **높음(P0)**: `qesdk-manager`가 `IQesdSys`를 무한 대기하며 **144건 경고** + CPU 스핀. | **[02 패치](../patches/tb710fu/opt/power/02-fix-r2-qesdsys-host.patch)**: `.rc`와 런처 인자 모두 R2 지문으로 갱신. |
| **`gscutil`** | `/system/etc/init/gscutil.rc` | `on post-fs`에서 `wait /dev/tpm0 10` 후 실행. | **높음(P0)**: TB710FU에 `/dev/tpm0` 없음 → **매 부팅 10초 강제 지연** 후 실패. | **[03 패치](../patches/tb710fu/opt/power/03-disable-unavailable-donor-daemons.patch)**로 주석 비활성화. |
| **`trusty_security_vm_launcher`** | `/system_ext/etc/init/desktop-trusty_security_vm_launcher.rc` + `/system/build.prop:137` | `trusty.security_vm.enabled=1` + `protected_vm.supported=""` → `on init` 기동 (`oneshot` 없음!). | **높음(P0)**: TB710FU는 QTI KeyMint/Gatekeeper 사용. 미사용 200 MiB Trusty VM 기동/재시작 루프 위험. | **[03 패치](../patches/tb710fu/opt/power/03-disable-unavailable-donor-daemons.patch)**: `trusty.security_vm.enabled=0`. |
| **`check_tpm_clear` / `ec_crash_collector` / `udsattestation`** | `/system/etc/init/{check_tpm_clear,ec_crash_collector,udsattestation}.rc` | 각각 `post-fs-data` / `boot_completed` / `class main`에서 자동 실행. | **중간(P0)**: TPM·`cros_ec` 부재로 불필요한 부팅 실패 로그·프로세스 생성. | **[03 패치](../patches/tb710fu/opt/power/03-disable-unavailable-donor-daemons.patch)**로 비활성화. |
| **`vendor.imsdaemon` / `ims-dataservice-daemon` / `ims_rtp_daemon` / `ipacm-diag`** | `/vendor/etc/init/{imsdaemon,ims-dataservice-daemon,ims_rtp_daemon,ipacm-diag}.rc` | `class main` 자동 실행 (`init.class_main.sh`가 `qcrild`만 정지). | **높음(P1)**: Wi-Fi 전용 태블릿(`ro.baseband=apq`)에서 **72건 IWLAN 대기 경고** + 불필요한 `radio` 데몬 상주. | **[gb-tb710fu-wifi-only-ims-override.rc](../patches/tb710fu/opt/power/gb-tb710fu-wifi-only-ims-override.rc)** (`/product/etc/init/`). |
| **`vendor.cnd`** | `/vendor/etc/init/cnd.rc` | `class main` (`wakelock` 그룹 포함, `libcne.so`에 IWLAN 코드 포함). | **주의(보류)**: 일부 QTI Wi-Fi 스택 연동 가능성이 있어 이미지에서 강제 차단하지 않고 ADB로 IWLAN 로그 잔존 여부 확인 후 결정. | 실측 후 판단(보류). |
| **`com.google.android.desktop.tips`** | `/product/priv-app/DesktopTips/DesktopTips.apk` | 프리인스톨 특권 앱 (`WAKE_LOCK`, `RECEIVE_BOOT_COMPLETED`, ExoPlayer + Compose 무한 애니메이션). | **치명적(P0/런타임)**: **23,895프레임(60.07% jank), CPU 23%**, SF 144 Hz 고정 및 과열의 직접 주범. | **즉시 ADB 비활성화** (`pm disable-user`) 권장. |
| **`com.android.desktop.serviceability` & `diag-service`** | `/system_ext/priv-app/com.android.desktop.serviceability`, `/system_ext/etc/init/diag-service.rc`, `/product/etc/build.prop:203` | `diag-service.rc` 자체는 이미 `disabled`+`oneshot`(양호). 단, 앱이 Dell `VendorServiceabilityService` 바인드 시도하며 `diagnostics.record.enable=true`. | **중간(P1)**: **Factory Diagnostics 2회 크래시** 및 진단 기록 오버헤드. | **[04 패치](../patches/tb710fu/opt/power/04-sf-adpf-blur-and-diag-tuning.patch)**(`diagnostics.record.enable=false`) + **ADB 앱 비활성화**. |
| **`gscd` / `timberslide`** | `/system/etc/init/{gscd,timberslide}.rc` + `/system_ext/etc/init/gb-tb710fu-{gsc,timberslide}-capability.rc` | **이미 R2에서 `override` + `disabled` 완료**. | 정상 차단됨. 추가 패치 불필요. | 유지. |
| **`qspmsvc`** | `/system_ext/etc/init/qspmsvc.rc` | `sys.boot_completed=1`에 시작. vendor `qspmhal-service` + `ro.vendor.qspm.enable=true` + `qspm.policy`(`lseek: 1` 포함)와 쌍을 이룸. | 순정 QSPM 스택과 정상 호환. | 유지(ADB로 로그만 확인). |
| **`serialservice` / `rpmb_dev`** | `/system_ext/etc/init/{serialservice,rpmb_dev.desktop.system}.rc` | `serialservice`는 `disabled`+`oneshot`(lazy AIDL). `rpmb_dev`는 `disabled`이며 `trusty.security_vm.nonsecure_vm_ready=1` 조건부. | `03 패치`로 `trusty.security_vm.enabled=0`이 되면 `rpmb_dev`/`storageproxyd_desktop`/`pinweaver_storaged` 모두 완전 휴면. | 유지(03 패치로 자동 차단). |
| **`traced` / `traced_probes`** | `/system/etc/init/perfetto.rc` | `persist.traced.enable=1` (순정 059와 동일). 단 R2 `system_ext/etc/build.prop`에 `ro.debuggable=1`이 있어 `persistent_sysui_tracing_for_bugreport` 활성 여부만 확인 필요. | 트레이스 세션이 없으면 유휴 대기. `traced.relay_producer_port=vsock://-1:2010`은 `enable=2`일 때만 사용. | 유지(ADB로 활성 세션 여부 확인). |
| **`update_engine`** | `/system/etc/init/update_engine.rc` | `ro.boot.slot_suffix=*` 조건으로 자동 활성화(`wakelock` 그룹 보유). | 포크 기기에서 불필요한 OTA 폴링·wakelock. | 기존 `patches/tb710fu/peripherals/system/disable-update-engine.patch` 활용(중복 패치 생략). |
| **`gb-boot-logger`** | `/system_ext/etc/init/gb-boot-logger.rc` | `early-init` 시작, 120초·4 MiB 상한 `oneshot`. | 부팅 2분 후 자동 종료(유휴 발열 무관). | 유지. |

---

## 4. 안전한 튜닝 전략과 열 히스테리시스 주의사항

1. **하드웨어 열 임계치는 상향하지 않는다**: `thermal-engine_gpu_0.conf`(skin 43°C → 834 MHz, 45°C → 720 MHz, 해제 40°C/43°C)와 `thermal-engine_cpu_0.conf`(`rear-tof-therm` 37~53°C)는 Lenovo TB710FU 섀시·배터리 안전 설계다. 열이 50.8°C까지 올라간 것은 임계치가 낮아서가 아니라 **크래시 루프(161회 SIGSYS + 944회 `smcinvoke` + 216회 QESD/IWLAN 대기) + `DesktopTips` 144 Hz 연속 렌더링 + GPU 블러/미스드 프레임** 때문이다.
2. **왜 42.4°C에서도 Thermal Status 3과 GPU 스로틀링이 풀리지 않았나**:
   - `thermal-engine_gpu_0.conf`의 1단계 해제 온도가 **40.0°C(`thresholds_clr 40000`)**이므로, 43°C 이상으로 한 번 올라간 뒤에는 40.0°C 아래로 식기 전까지 `CoolingDevice{mName=gpu}`가 해제되지 않는다.
   - Android `IThermal` 콜백도 SEVERE(46.5°C) 진입 후 히스테리시스 구간을 빠져나오기 전까지 캐시된 Status 3을 유지한다. 열원을 먼저 제거해 38~40°C 이하로 내려가면 스로틀링과 Status 3이 자연 해제된다.
3. **권장 적용 순서**:
   - **즉시(리플래시 없음)**: 아래 5.1절 ADB 완화 명령으로 `DesktopTips`·`serviceability` 비활성화, 120 Hz 상한, 화면 꺼짐 2~5분 적용.
   - **이미지 리팩(Phase 2.5)**: [01](../patches/tb710fu/opt/power/01-fix-r2-seccomp-compat.patch) → [02](../patches/tb710fu/opt/power/02-fix-r2-qesdsys-host.patch) → [03](../patches/tb710fu/opt/power/03-disable-unavailable-donor-daemons.patch) → [04](../patches/tb710fu/opt/power/04-sf-adpf-blur-and-diag-tuning.patch) + [gb-tb710fu-wifi-only-ims-override.rc](../patches/tb710fu/opt/power/gb-tb710fu-wifi-only-ims-override.rc) 순서로 적용 후 `stability-soak-suite.sh`로 회귀 검증.

---

## 5. ADB 즉시 완화 및 검증 명령어

### 5.1 리플래시 없이 즉시 적용 가능한 런타임 완화 (되돌리기 가능)

HSUM(`ro.fw.mu.headless_system_user=true`) 환경이므로 현재 활성 사용자 ID(`am get-current-user`)를 먼저 조회해 적용한다.

```sh
# 1) 현재 포그라운드 사용자 ID 확인 (예: 10 또는 11)
U=$(adb shell am get-current-user | tr -d '\r')
echo "Current user: $U"

# 2) Google Desktop Tips(23,895프레임/60% jank 주범) & Factory Diagnostics(VendorServiceabilityService 크래시) 비활성화
adb shell pm disable-user --user "$U" com.google.android.desktop.tips
adb shell pm disable-user --user "$U" com.android.desktop.serviceability
adb shell am force-stop com.google.android.desktop.tips
adb shell am force-stop com.android.desktop.serviceability

# 3) 최대 주사율을 순정 059 기본값인 120 Hz로 제한 (6.94 ms → 8.33 ms 프레임 여유 +20%, 발열/전력 대폭 감소)
#    배터리 최우선 시 90.0 또는 60.0 선택 가능
adb shell settings put system peak_refresh_rate 120.0

# 4) 화면 자동 꺼짐을 10분(600000) → 3분(180000)으로 단축해 유휴 과열·배터리 소모 방지
adb shell settings put system screen_off_timeout 180000

# (원복 필요 시)
# adb shell pm enable --user "$U" com.google.android.desktop.tips
# adb shell pm enable --user "$U" com.android.desktop.serviceability
# adb shell settings delete system peak_refresh_rate
# adb shell settings put system screen_off_timeout 600000
```

### 5.2 패치 적용 전/후 검증 명령어 (읽기 전용)

```sh
# 1) P0: seccomp bind-mount & QESD 호스트 정상 기동 확인 (01, 02 패치)
adb shell 'mount | grep seccomp_policy'
adb shell 'getprop init.svc.vendor.qesdk-securitymgr; getprop init.svc.vendor.qsap.qapeservice; getprop init.svc.gb-qesdsys'
adb shell 'service check vendor.qti.qesdsys.IQesdSys/default'

# 2) P0: SIGSYS / smcinvoke / QESD / IWLAN / serviceability 로그 카운트 (부팅 5분 후 0건 목표)
adb shell 'logcat -d | grep -cE "SIGSYS|qesdk-securitymgr|qsap_qapeservice"'
adb shell 'dmesg | grep -c "smcinvoke"'
adb shell 'logcat -d | grep -cE "qesdkSysService|IIWlan|VendorServiceabilityService"'

# 3) P0/P1: 미사용 donor/IMS 데몬 및 Trusty VM 비활성화 확인 (03 패치 + IMS 오버라이드)
adb shell 'getprop trusty.security_vm.enabled; getprop init.svc.trusty_security_vm_launcher'
adb shell 'getprop init.svc.vendor.imsdaemon; getprop init.svc.vendor.ims-dataservice-daemon; getprop init.svc.vendor.ims_rtp_daemon; getprop init.svc.vendor.ipacm-diag'
adb shell 'logcat -d -b events | grep -E "boot_progress_pms_start|boot_progress_enable_screen"'

# 4) P1: SurfaceFlinger ADPF / blur / layer caching / GPU missed frames 확인 (04 패치)
adb shell 'getprop ro.surface_flinger.supports_background_blur; getprop debug.sf.enable_adpf_cpu_hint; getprop debug.sf.enable_layer_caching; getprop debug.sf.earlyGl.sf.duration'
adb shell 'dumpsys SurfaceFlinger | grep -E "Total missed frame count|GPU missed|HWC missed|refresh-rate|Active mode|supports_background_blur"'

# 5) 발열·GPU 쿨링·CPU 점유율·깊은 절전(s2idle) 검증
adb shell 'dumpsys thermalservice | head -n 45'
adb shell 'top -b -n 1 -o %CPU,PID,ARGS | head -n 20'
adb shell 'cat /sys/power/mem_sleep; cat /sys/power/suspend_stats/success; cat /sys/power/suspend_stats/fail; cat /sys/devices/system/cpu/qcom_lpm/parameters/sleep_disabled'
adb shell 'dumpsys deviceidle | grep -E "mState=|mLightState=|mDeepEnabled=|mLightEnabled="'
adb shell 'dumpsys power | grep -E "Wake Locks|mUseAutoSuspend|mHalAutoSuspendModeEnabled"'
```
