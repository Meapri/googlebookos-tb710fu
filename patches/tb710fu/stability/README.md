# TB710FU 12 GB · R2 안정성 변경 후보

**기본 배포본은 유지한다.** 두 패치는 R2의 `/system/build.prop` 복사본을 대상으로 한 비교 실험용이다. 자동 적용하거나 기기에 쓰는 경로는 없다. 조기 앱 종료, 충전 이상, 과열 또는 절전 장애를 재현했다는 의미도 없다. [실기기 시험 순서](../../../docs/stability-hardening.md)

## 대조 범위

- R2는 `tb710fu-assets/releases/alpha1-r2-device/`의 `boot`, `vendor_boot`, `vendor`, `system`, `system_ext`, `product`다. gzip 해제 후 6/6개가 `IMAGES_SHA256SUMS`와 일치했다. `boot`는 헤더와 내장 IKCONFIG를 검사했다.
- ROW는 `tb710fu-assets/stock/TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327.7z`의 `image/vendor_boot.img` 및 `super_2`부터 `super_8`까지다. 8/8개의 원본 SHA-256이 [기존 파티션 표](../peripherals/evidence/images.tsv)와 일치했다. R2에 포함되지 않은 `system_dlkm`·`vendor_dlkm`의 판단은 이 ROW를 보존한 경우에 한한다.
- ext4는 7zz, EROFS는 슈퍼블록의 길이만큼 읽은 뒤 `fsck.erofs --extract`, vendor_boot v4의 램디스크는 헤더의 조각 표와 LZ4·CPIO로 읽었다. [선택한 66개 경로의 크기와 SHA-256](image-evidence.tsv)에서 `vendor_boot/`는 램디스크 내부이며 `bootconfig`는 별도 헤더 영역이다. `-`는 해당 배포본에 그 파일 또는 파티션이 없다는 뜻이다. `/data`, 부팅 뒤 적용값, 실제 보드의 드라이버 적재는 이 비교에 포함되지 않는다.

## 확인한 차이와 보류한 변경

### zram과 VM

1. 양쪽 `/vendor/etc/fstab.qcom`과 `vendor_boot/first_stage_ramdisk/fstab.qcom`에 swap 행은 없다. 양쪽 `/vendor/etc/init/init.extend_reclaim.rc:1–15`에서 부팅 완료 시 `swapon_zram`을 거쳐 `swapon_all /vendor/etc/fstab.zram_wb`를 요청한다. 대상 파일 1행은 `/dev/block/zram0`, `zramsize=80%,zram_backingdev_size=prop`이다. `/vendor/bin/init.kernel.post_boot.sh:42–47,124–126`의 75%·6144 MiB 제한 함수 호출은 주석이다. `init.qcom.post_boot.sh:584–614`의 별도 4096 MiB 제한도 TB710FU 활성값으로 간주할 근거가 없다. `/vendor/build.prop:103`은 `pineapple`이다.
2. ROW의 `/system/etc/init/init-mmd-prop.rc`는 `mmd.enabled_aconfig=false`를 설정한다. R2에서는 `/system/etc/init/mmd.rc:20–41`이 부팅 완료 후 `mmd --set-property`를 실행하고 플래그가 참이면 `mmd_setup`, 설정 완료 후 `mmd`를 시작한다. R2 `/system/etc/aconfig/`의 `package.map`과 `flag.map`에서 `android.mmd.flags/mmd_enabled`는 패키지 47, 시작 인덱스 506, 상대 인덱스 0이다. `flag.val`의 0 기준 오프셋 533(27+506)은 1이다. `libfs_mgr.so`에는 mmd가 담당할 때 zram 설정을 건너뛰는 메시지가 있다. 두 경로의 용량을 더하거나 이중 활성화가 일어났다고 볼 수 없다.
3. R2 `/system/build.prop:145–151,160`은 `mmd.zram.enabled=true`, 크기 `150%`, writeback과 재압축 활성, 백업 장치 8,589,934,592바이트, 최소 여유 8192 MiB, `ro.config.ram_based_swap=true`를 선언한다. **8192 MiB는 RAM SKU 표기가 아니다.** R2 부트 설정은 `CONFIG_SWAP=y`, `CONFIG_PSI=y`, `CONFIG_ZRAM=m`, 기본 `lzo-rle`, `CONFIG_ZRAM_WRITEBACK` 비활성이다. ROW `system_dlkm/lib/modules/*/modules.load:5`의 `zram.ko`에는 `mm_stat`·`comp_algorithm`이 있으나 `backing_dev`·`writeback`·`recomp_algorithm` 문자열이 없다. 동봉 커널 `drivers/block/zram/zram_drv.c:1865–1899`도 writeback 노드를 조건부로 둔다. R2 `mmd_setup`에는 커널 미지원 시 각 기능을 생략하는 메시지가 있다. 실패나 8 GiB 파일 생성을 단정하지 않는다.
4. R2 `boot.img` 명령줄은 `gb_vm_pool_mib=2048`이다. 4096 MiB는 별도 빌드에서만 검증할 조건이다. 메뉴, 부팅 요청, 실제 게스트 메모리를 구분한다. 호스트 `MemTotal`에서 VM 크기를 다시 빼거나 zram 논리 크기를 물리 메모리 사용량으로 환산하지 않는다. `/proc/swaps`와 `disksize`로 활성 크기, `mm_stat` 세 번째 값으로 실제 zram 메모리 사용량을 확인한다.

### LMKD와 ART

- R2와 ROW 각각 `/system/build.prop`, `/vendor/build.prop`, `/{product,system_ext}/etc/build.prop` 네 파일에서 활성 `ro.lmk.*`, `persist.device_config.lmkd_native.*`, `ro.config.low_ram` 대입은 0건이다. 양쪽 `vendor/build.prop:149–155,194`의 힙 시작·증가 한도·최대값은 `16m/288m/512m`, 사용률 `0.5`, 여유 `8m/32m`다. `init.target.rc:211–215`에서 밀도 560·640에 따라 증가 한도 256m·512m를 따로 요청한다. ROW `system/build.prop:82`에는 `heapsize=36m`도 있다. 최종값은 `properties.tsv`에서 확인한다.
- R2 `/system/etc/init/hw/init.rc:455–461`은 lmkd를 직접 시작한다. ROW 477–489행은 영구 속성 준비 후 시작한다. R2 `lmkd.rc:32–33,44–45,68–69`에 `relaxed_available_memory`, `psi_window_size_ms`, `swap_compression_ratio_div` 변경 감시가 추가됐다. 양쪽 `/vendor/etc/init/hw/init.qcom.rc:521–534`는 부팅 완료 시 재초기화를 요청한다. `init.kernel.post_boot-memory.sh`에는 추산 RAM 8 GiB **이상**의 공통 분기가 있다. 12 GB 앱 종료의 원인이나 별도 8 GB 고정 프로필은 확인되지 않아 힙·LMKD를 바꾸지 않는다.

### 발열·충전·절전

| 영역 | 이미지 근거 | 기기에서 확인할 것 |
| --- | --- | --- |
| 발열 | 양쪽 `/vendor/etc/thermal-engine*.conf` 16/16개가 동일하다. 기본 파일은 주석뿐이고 `thermal_user_case.conf:1–5`가 프로필을 묶는다. `battery_0`은 `pm8550b-chg-therm`, `cpu_0`은 `rear-tof-therm`, `gpu_0`은 `skin-msm-therm`을 참조한다. `init/init_thermal-engine-v2.rc:7–16`은 `thermal-engine`을 부팅 완료 때 재시작한다. `init/android.hardware.thermal-service.qti.rc:35–39`는 `vendor.thermal-hal`을 선언한다. | 선택된 프로필, 센서 존재, 냉각 단계와 CPU 상한이 부하 해제 뒤 회복되는지 확인한다. |
| 전력 | 네 파티션의 외부 파일 목록에서 `thermal_info_config*.json`, `powerhint*.json`은 찾지 못했다. 양쪽 `/vendor/etc/powerhint.xml`은 동일하며 `Config` 38개 중 26개가 `Target`에 `pineapple`을 포함한다. `init/android.hardware.power-service.rc:1`의 서비스는 `vendor.power`다. | 실제 힌트 선택과 성능 제한의 인과관계는 주파수만으로 판단하지 않는다. |
| 충전 | ROW `vendor_dlkm/lib/modules/modules.load:147–148`에 `cps_wls_charger`와 `hall_detect`가 있다. 두 모듈과 `qti_battery_charger`는 R2 램디스크와 바이트가 같다. 램디스크의 펜 모듈은 `modules.load.recovery:255–256`에만 있다. `vendor.lenovo.hardware.battery-service.rc:1`의 `battery_aidl_service` 바이너리에 `wls_tx/cmd`와 `wls_tx_bot/cmd` 경로가 있다. `android.hardware.health-service.qti.rc:1,8`은 일반 HAL과 충전 전용 서비스를 분리한다. | 펜 부착·분리, 유선 급전과의 동시 동작, 양쪽 잔량·온도 변화를 관측한다. 노드 존재만으로 실제 전력 전달을 확정하지 않는다. |
| SELinux | `/vendor/etc/selinux/vendor_file_contexts:746–750`의 펜 노드는 `vendor_sysfs_factory`다. `vendor_sepolicy.cil:21,26–29,3928–3935`에 wls_tx wakeup 라벨과 배터리 HAL 읽기 규칙이 있다. `/system/etc/selinux/plat_sepolicy.cil:73519–73552`에는 `system_suspend`의 전원 제어 및 통계 읽기가 있다. | HAL 권한과 셸 권한은 다르다. 접근 거부를 분리하고 포괄적 허용 규칙은 추가하지 않는다. |
| 절전 | `android.system.suspend-service.rc:1–8`은 `early_hal` 및 `BLOCK_SUSPEND`를 사용한다. R2 `init.rc:444–446,1167`에서 state·wakeup_count·autosleep 소유자를 설정한다. `CONFIG_SUSPEND=y`, `CONFIG_PM_SLEEP=y`이나 `CONFIG_PM_AUTOSLEEP`은 꺼져 있다. 확인한 init RC에 `pm_async` 강제 설정은 없다. `product/etc/build.prop:151–154`는 Bluetooth 절전 중 ACL 분리 등 네 옵션을 켠다. | 화면 꺼짐, 커널 suspend 성공, deep 모드, 복귀 후 실제 입력·연결을 따로 판정한다. `wakeup_sources`는 진단용이다. |

## 오프라인 비교 실험

R2 `system/build.prop`의 SHA-256이 `6278498a6d18fd1fe85717bd55050c3642cff204f0646090de68b39cebf8e70c`인지 먼저 확인한다. 별도 작업 디렉터리에서 `system/build.prop`을 원본 그대로 복사해 단계별로 `git apply --check` 후 `git apply`한다. 다음 단계로 넘어가기 전에 같은 VM·충전 조건에서 기준선을 반복한다.

1. [01-mmd-kernel-features.patch](01-mmd-kernel-features.patch)는 150%를 유지하고 커널에서 확인되지 않은 writeback·큐 조정·재압축 요청만 끈다. 백업 크기와 여유 공간 값은 비활성 상태로 남긴다. 이미 런타임에서 생략된다면 성능 차이가 없을 수도 있다.
2. [02-mmd-row-size.patch](02-mmd-row-size.patch)는 01 적용본에 한해 mmd 크기를 ROW fstab과 같은 80%로 바꾼다. 압축 비용 감소 가능성과 swap 여유 감소로 인한 조기 종료 위험을 함께 비교한다. 80%는 검증된 최적값이 아니다.

두 패치는 역순 `git apply -R`로 원본을 복원할 수 있다. 새 OOM·ANR, 앱 유지율 악화, 반복되는 full PSI 증가나 서비스 실패가 보이면 채택을 보류한다. 이 폴더에는 기기 플래시, 실행 중 swap 재설정, 열 한계·충전 전류·절전 정책 변경이 없다.
