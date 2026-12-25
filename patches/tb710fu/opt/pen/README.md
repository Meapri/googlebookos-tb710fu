# TB710FU Lenovo Tab Pen Pro (`17ef:61a1`) 활성화 패치 후보

상세 원인 분석·역어셈블리·SELinux 검증 근거와 실기기 확인 명령은 [opt-pen-bringup.md](../../../../docs/opt-pen-bringup.md)에 정리했다.

## 구성 파일

| 파일 | 배치 경로 | 용도 |
| --- | --- | --- |
| [gb-tb710fu-pen-enable.rc](gb-tb710fu-pen-enable.rc) | `/system_ext/etc/init/gb-tb710fu-pen-enable.rc` | **안 A (`system_ext` EROFS, `pack-custom-r2.sh` 친화적)**. `sys.boot_completed=1`에서 `/proc/pen_type=5`, `/proc/support_pen=1`, `/proc/haptics=1` 기록 |
| [gb-tb710fu-pen-proc.cil](gb-tb710fu-pen-proc.cil) | `/system_ext/etc/selinux/system_ext_sepolicy.cil` 추가 조각 | 안 A 필수 SELinux 정책. 3개 `/proc` 노드만 `gb_nvt_pen_proc`로 라벨링하고 `init`에만 `open/getattr/write`, `shell`에는 `ls -Z`용 `getattr`만 허용 |
| [gb-tb710fu-pen-proc-mapping-34.0.cil](gb-tb710fu-pen-proc-mapping-34.0.cil) | `/system_ext/etc/selinux/mapping/34.0.cil` 추가 조각 (선택) | 안 A에서 `hal_lenovotouchscreen_default` 및 `vendor_init_34_0`의 기존 `proc_34_0` 접근을 유지 |
| [vendor.lenovo.pen-enable.rc](vendor.lenovo.pen-enable.rc) | `/vendor/etc/init/vendor.lenovo.pen-enable.rc` | **안 B (`vendor` ext4, SELinux 무변경)**. 기존 `vendor_init` 권한(`plat_sepolicy.cil:78166,78254` + `vendor_sepolicy.cil:7617`)만으로 동일 3개 노드 기록 |
| [verify.py](verify.py) | 오프라인 검증 스크립트 | `.rc` 구문, 드라이버 1바이트 hex 제약, `sys.boot_completed=1` 타이밍, CIL 괄호/최소권한 검증 |

## 오프라인 검증

```sh
python3 patches/tb710fu/opt/pen/verify.py
```

두 안(안 A `system_ext` 또는 안 B `vendor`) 중 **하나만** 선택해 적용한다.
