# TB710FU 144Hz 디스플레이·SurfaceFlinger·자동회전 최적화 패치

대상 원본은 `googlebookos-tb710fu-alpha1-r2-device-20261021` (`CL3B.260622.276.R2`)이며, 대조 기준 순정은 `TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327`이다. 상세 근거와 실기기 ADB 검증 절차는 [docs/opt-display-144hz.md](../../../../docs/opt-display-144hz.md)에 정리했다.

## 원본 파일 SHA-256 검증

패치 적용 전 R2 추출본 해시가 아래와 일치하는지 확인한다.

| 대상 경로 | R2 원본 SHA-256 |
| --- | --- |
| `/system/build.prop` | `6278498a6d18fd1fe85717bd55050c3642cff204f0646090de68b39cebf8e70c` |
| `/product/etc/build.prop` | `0688ac46882f7d9fc7e0004b68530c5b88405cc9c52e95e3ead61c4720d5c841` |
| `/vendor/build.prop` (보존, 미수정) | `8b9649df095e7504a1f2ed7e98a8e132dd4ba7cf0221c7f367c2bbc72effe170` |

## 구성 파일

| 파일 | 대상 파티션 / 경로 | 역할 | 비고 |
| --- | --- | --- | --- |
| [01-auto-rotation-enable.patch](01-auto-rotation-enable.patch) | `/system/build.prop` | `config.override_forced_orient=true` 추가 (`android.hardware.type.pc` 유지하면서 `mDefaultFixedToUserRotation=true` 해제) | `hide-software-update-pref.patch`, `stability/01-mmd-kernel-features.patch`와 컨텍스트 충돌 없음 |
| [02-sf-idle-timer-row.patch](02-sf-idle-timer-row.patch) | `/system/build.prop` | `ro.surface_flinger.set_idle_timer_ms=2000`, `ro.surface_flinger.display_update_imminent_timeout_ms=1000` (ROW 059 기준 복원) | 134행 `software_update_preference_visibility`와 인접하므로 `hide-software-update-pref.patch`와 함께 적용 시 3-way 병합 필요 |
| [03-early-boot-landscape.patch](03-early-boot-landscape.patch) | `/product/etc/build.prop` | `ro.bootanim.set_orientation_logical_0=ORIENTATION_90`, `ro.setupwizard.rotation_locked=false` | 기존 `patches/tb710fu/peripherals/product/landscape-boot.patch`와 동일 키이므로 중복 적용 금지 |
| [gb-display-144hz.rc](gb-display-144hz.rc) | `/system_ext/etc/init/gb-display-144hz.rc` (`0644 root:root`) | **Stage 1**: `on early-boot`에서 `/vendor/build.prop`의 60Hz `debug.sf.*`를 144Hz 동적 `WorkDuration` + `auto_latch_unsignaled=1` + `predict_hwc_composition_strategy=1`로 재정의 | `vendor.img` 무수정 유지 (`on early-boot`는 모든 `build.prop` 적재 뒤, `on boot`의 `surfaceflinger` 시작 직전에 실행) |
| [gb-display-144hz-nobackpressure.rc](gb-display-144hz-nobackpressure.rc) | `/system_ext/etc/init/gb-display-144hz-nobackpressure.rc` (`0644 root:root`) | **Stage 2 (선택 A/B)**: `debug.sf.enable_gl_backpressure=0` | Stage 1 이후에도 `GPU missed frame count`가 높을 때만 추가 실험 |
| [rro-tablet-rotation/](rro-tablet-rotation/) | `/product/overlay/Tb710fuRotationOverlay.apk` (선택) | `config_allowAllRotations=true` (180° 역방향 가로), `config_enableLockScreenRotation=true` (ROW 059 `framework-res.apk` 기준 복원) | `build-rro.sh`로 R2 `framework-res.apk` 대상 빌드 후 서명 필요 |

## 적용 및 롤백 확인

```sh
# 1) build.prop 패치 적용 (추출된 루트에서 system/build.prop, product/etc/build.prop 존재 시)
git apply --check patches/tb710fu/opt/display/01-auto-rotation-enable.patch
git apply patches/tb710fu/opt/display/01-auto-rotation-enable.patch

git apply --check patches/tb710fu/opt/display/02-sf-idle-timer-row.patch
git apply patches/tb710fu/opt/display/02-sf-idle-timer-row.patch

# landscape-boot.patch 미적용 상태일 때만:
git apply --check patches/tb710fu/opt/display/03-early-boot-landscape.patch
git apply patches/tb710fu/opt/display/03-early-boot-landscape.patch

# 2) Stage 1 init drop-in 배치 (vendor 무수정)
install -m 0644 patches/tb710fu/opt/display/gb-display-144hz.rc \
  "$SYSTEM_EXT_ROOT/etc/init/gb-display-144hz.rc"

# 3) 선택: 180°/잠금화면 회전 정적 RRO 빌드 (플랫폼/프로덕트 키로 서명)
patches/tb710fu/opt/display/rro-tablet-rotation/build-rro.sh \
  "$SYSTEM_ROOT/system/framework/framework-res.apk" \
  "$PRODUCT_ROOT/overlay/Tb710fuRotationOverlay.apk" \
  "$SIGN_KEY_PK8" "$SIGN_CERT_PEM"

# 롤백
git apply -R patches/tb710fu/opt/display/02-sf-idle-timer-row.patch
git apply -R patches/tb710fu/opt/display/01-auto-rotation-enable.patch
```
