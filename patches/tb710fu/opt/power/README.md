# TB710FU Alpha 1 R2 · 전력·발열·백그라운드 안정화 패치

`/vendor` 파티션은 그대로 보존하고, `system`, `system_ext`, `product` EROFS 파티션에만 적용할 수 있는 **검증·적용 테스트 완료** 패치 모음이다. 상세 원인과 실기기 검증 절차는 [docs/opt-power-thermal.md](../../../docs/opt-power-thermal.md)에 정리했다.

## 패치 목록

| 순서 | 파일 | 대상 파티션 / 경로 | 등급 | 목적 |
| --- | --- | --- | --- | --- |
| 01 | [01-fix-r2-seccomp-compat.patch](01-fix-r2-seccomp-compat.patch) | `system_ext/etc/init/gb-tb710fu-vendor-seccomp-compat.rc` | **P0** | R1 잔재 지문(`273.R1/16471258`)을 R2(`276.R2/16560795`) + TB710FU vendor 059 속성으로 수정하고 `on post-fs`로 앞당겨, R2에 이미 포함된 `lseek: 1` seccomp 정책을 `class hal`/`main` 시작 전에 bind-mount한다. `qesdk-securitymgr`(146회)·`qsap.qapeservice`(15회) SIGSYS 크래시 루프와 연쇄 `smcinvoke`(944건) 오류 제거. |
| 02 | [02-fix-r2-qesdsys-host.patch](02-fix-r2-qesdsys-host.patch) | `system_ext/etc/init/gb-tb710fu-qesdsys-host.rc`, `system_ext/bin/gb-qesdsys` | **P0** | 두 파일에 남은 R1 지문(`273.R1/16471258`)을 R2(`276.R2/16560795`)로 갱신해 `QesdSysHost`의 `Build.FINGERPRINT` 계약을 통과시키고 `IQesdSys/default`를 정상 게시한다. QESD 대기 경고(144건) 제거. |
| 03 | [03-disable-unavailable-donor-daemons.patch](03-disable-unavailable-donor-daemons.patch) | `system/etc/init/{gscutil,check_tpm_clear,ec_crash_collector,udsattestation}.rc`, `system/build.prop` | **P0** | TB710FU에 없는 TPM/GSC/Chrome EC 부팅 훅(`gscutil`의 `wait /dev/tpm0 10` 10초 지연 포함)과 미사용 Trusty Security VM(`trusty.security_vm.enabled=0`) 자동 실행을 중지한다. |
| 04 | [04-sf-adpf-blur-and-diag-tuning.patch](04-sf-adpf-blur-and-diag-tuning.patch) | `system/build.prop`, `product/etc/build.prop` | **P1** | 순정 059 기준 `ro.surface_flinger.supports_background_blur=0`, `ro.charger.enable_suspend=1` 복원; Dell Mica 전용 `persist.vendor.desktop.diagnostics.record.enable=false`; SurfaceFlinger ADPF CPU 힌트(`debug.sf.enable_adpf_cpu_hint=1`), 정적 레이어 캐싱(`debug.sf.enable_layer_caching=1`), GPU 클라이언트 합성 여유 시간(`debug.sf.earlyGl.sf.duration=8333333`) 적용. |
| — | [gb-tb710fu-wifi-only-ims-override.rc](gb-tb710fu-wifi-only-ims-override.rc) | `/product/etc/init/gb-tb710fu-wifi-only-ims-override.rc` (신규) | **P1** | Wi-Fi 전용 기기(`ro.baseband=apq`)에서 불필요하게 실행되는 셀룰러 IMS·IPA 진단 데몬 4종(`vendor.imsdaemon`, `vendor.ims-dataservice-daemon`, `vendor.ims_rtp_daemon`, `vendor.ipacm-diag`)을 `/product/etc/init/`(vendor 이후 파싱)에서 `override` + `disabled`로 중지한다. |

> `update_engine` 비활성화는 기존 `patches/tb710fu/peripherals/system/disable-update-engine.patch`에서 다루므로 중복하지 않는다. Lenovo 순정 `thermal-engine_*.conf`의 하드웨어 열 보호 임계치는 안전 마진 유지를 위해 상향하지 않는다.

## R2 원본 파일 SHA-256 기준선

| R2 이미지 내부 경로 | 원본 SHA-256 |
| --- | --- |
| `system_ext/etc/init/gb-tb710fu-vendor-seccomp-compat.rc` | `392e9a1d92fe3ab7827b9b4a402a518c0acd87ae44ccde3f720bb4bd038c1668` |
| `system_ext/etc/init/gb-tb710fu-qesdsys-host.rc` | `9e8d21818ab3eb83aea079e16820ea0dab20d70f81b967fef59b9fa1bac3048e` |
| `system_ext/bin/gb-qesdsys` | `64de8c57a7e7902135c82933442ff9609c4c75c0ed0c9b596499f26cb340edbd` |
| `system/build.prop` | `6278498a6d18fd1fe85717bd55050c3642cff204f0646090de68b39cebf8e70c` |
| `product/etc/build.prop` | `0688ac46882f7d9fc7e0004b68530c5b88405cc9c52e95e3ead61c4720d5c841` |
| `system/etc/init/gscutil.rc` | `af331819e18ea13ee5ea2cd03b6d89902100e5e15c80ee441979b3b48b9d44a2` |
| `system/etc/init/check_tpm_clear.rc` | `844e7dee248254f44324e3b2f6aacdf083bbf3a1607a3a5ea58de753c60e1796` |
| `system/etc/init/ec_crash_collector.rc` | `3127fe59d1bf298473d1db63f7ac17e09b6438f01a00b67a98ac2bf4af098f65` |
| `system/etc/init/udsattestation.rc` | `0f50867e71646e0cc5dba3aa90b1610fcc1c2d5549eefb705881e9ebdd8d806d` |

## 오프라인 적용·복원 검증

R2 파티션에서 추출한 작업 디렉터리(루트 아래 `system/`, `system_ext/`, `product/`)에서 순서대로 검사·적용한다. 기존 `peripherals/`(BT, Software Update) 및 `stability/`(mmd) 패치와 겹치지 않도록 컨텍스트를 분리해 두었다.

```sh
# 1) 검사 및 적용
for p in 01-fix-r2-seccomp-compat.patch \
         02-fix-r2-qesdsys-host.patch \
         03-disable-unavailable-donor-daemons.patch \
         04-sf-adpf-blur-and-diag-tuning.patch; do
  git apply --check "$PATCH_DIR/$p"
  git apply "$PATCH_DIR/$p"
done

# 2) Wi-Fi 전용 IMS/IPA 진단 오버라이드 배치 (권한 0644, root:root, SELinux object_r:system_file:s0)
install -m 0644 "$PATCH_DIR/gb-tb710fu-wifi-only-ims-override.rc" \
  product/etc/init/gb-tb710fu-wifi-only-ims-override.rc

# 3) 역순 복원
rm -f product/etc/init/gb-tb710fu-wifi-only-ims-override.rc
for p in 04-sf-adpf-blur-and-diag-tuning.patch \
         03-disable-unavailable-donor-daemons.patch \
         02-fix-r2-qesdsys-host.patch \
         01-fix-r2-seccomp-compat.patch; do
  git apply -R "$PATCH_DIR/$p"
done
```

- 2026-12-25 기준 실제 R2 추출 파일 9개에 대해 단독 적용, `sh -n system_ext/bin/gb-qesdsys` 문법 검사, 역순 복원(원본 SHA-256 9/9 일치), 그리고 기존 `peripherals/` + `stability/` 5개 패치 위에 누적 적용까지 모두 통과했다.
