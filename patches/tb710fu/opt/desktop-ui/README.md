# TB710FU Desktop UI · 스케일링 · 회전 · 블로트 정리 후보 패치

기준 이미지는 `googlebookos-tb710fu-alpha1-r2-device-20261021`이다. 전체 감사 근거와 가역적 ADB 런타임 시험 명령은 [opt-desktop-ui.md](../../../../docs/opt-desktop-ui.md)에 정리했다.

## 파일 구성

| 파일 | 대상 경로(이미지 내부) | 용도 | 권장 여부 |
| --- | --- | --- | --- |
| [01-unlock-auto-rotation.patch](01-unlock-auto-rotation.patch) | `/product/etc/build.prop` | `config.override_forced_orient=true` 추가 (`android.hardware.type.pc` 유지 + 자동 회전 잠금 해제) | **권장** |
| [02-density-360dpi.patch](02-density-360dpi.patch) | `/product/etc/build.prop` | `ro.sf.lcd_density=360` (`1422×889 dp`, `2.25×`) — 터치+키보드 겸용 권장 스케일 | 선택(런타임 시험 후 적용) |
| [03-product-sysconfig-strip-dell-glowbar.patch](03-product-sysconfig-strip-dell-glowbar.patch) | `/product/etc/sysconfig/preinstalled-packages-*.xml` (5개) | Dell Mica 스텁 3종 및 `glowbar_disco` 신규 사용자 설치 차단 | 선택(아래 XML로도 차단 가능) |
| [gb-tb710fu-desktop-bloat-guard.xml](gb-tb710fu-desktop-bloat-guard.xml) | `/product/etc/sysconfig/gb-tb710fu-desktop-bloat-guard.xml` | `com.android.desktop.serviceability`·`Factory Diagnostics` 크래시 차단 + `PostManufacturing`·Dell·`glowbar_disco` 비활성화 | **권장** |
| [gb-tb710fu-disable-desktop-tips.xml](gb-tb710fu-disable-desktop-tips.xml) | `/product/etc/sysconfig/gb-tb710fu-disable-desktop-tips.xml` | `Google Desktop Tips` (`com.google.android.desktop.tips`) 고쟁크·CPU 소모 차단 | 권장(옵션) |

## 기준 파일 SHA-256 (Alpha 1 R2)

| 경로 | SHA-256 |
| --- | --- |
| `product/etc/build.prop` | `0688ac46882f7d9fc7e0004b68530c5b88405cc9c52e95e3ead61c4720d5c841` |
| `product/etc/sysconfig/preinstalled-packages-com.dell.diagnostics.xml` | `a5bbe2eca614d3e98e789eba933d0d1132ba2eafb384c75e5de3bc997a5803d5` |
| `product/etc/sysconfig/preinstalled-packages-com.dell.luxsharerma.xml` | `37f8805ca4b775aeac0923e0f22a4678050861944c116c06dab70606c0a5a264` |
| `product/etc/sysconfig/preinstalled-packages-com.dell.supportassist.alos.xml` | `882d3065ad9f31ea977a31918c1d7e1cd97b2f85b21dc81c9e46cc64806cb97d` |
| `product/etc/sysconfig/preinstalled-packages-glowbar_disco.xml` | `65f234e669168078b70a35150a0be17c013447e2b4337a464bf32d41142240cb` |
| `product/etc/sysconfig/preinstalled-packages-merged-product.xml` | `0da34a698c93e686e6abee53d18e5ff1c486f9f3375a162238af844f327f167f` |

## 오프라인 검증 및 적용

`product/` 트리가 추출된 별도 작업 디렉터리에서 실행한다. `01`·`02`는 기존 `patches/tb710fu/peripherals/product/{oobe-offline,landscape-boot}.patch` 및 `bluetooth/*.patch`와 겹치지 않는 행을 사용한다.

```sh
git apply --no-index --whitespace=error --check patches/tb710fu/opt/desktop-ui/01-unlock-auto-rotation.patch
git apply --no-index --whitespace=error --check patches/tb710fu/opt/desktop-ui/02-density-360dpi.patch
git apply --no-index --whitespace=error --check patches/tb710fu/opt/desktop-ui/03-product-sysconfig-strip-dell-glowbar.patch
```

드롭인 XML 파일은 리팩 시 `/product/etc/sysconfig/`에 `0644`, `u:object_r:system_file:s0`(기존 `/product/etc/sysconfig/google.xml`과 동일 메타데이터)로 배치한다.
