# TB710FU Pogo Keyboard (`17ef:6271`) → Googlebook OS Touch/Desktop Mode (`SW_TABLET_MODE`) Bridge

상세 프레임워크·커널·SELinux 역공학 근거와 실기기 검증 명령은 [opt-tablet-mode-bridge.md](../../../../docs/opt-tablet-mode-bridge.md)에 정리했다.

## 구성 파일

| 파일 | 배치 대상 (`system_ext` EROFS) | 용도 |
| --- | --- | --- |
| [gb_tablet_mode_bridge.c](gb_tablet_mode_bridge.c) | 빌드 후 `/system_ext/bin/gb_tablet_mode_bridge` (`0755 root:shell`) | `NETLINK_KOBJECT_UEVENT` + `/sys/devices/platform/soc/soc:lenovo_kb/kb_connect_status` 기반 제로 폴링 C 데몬. 키보드 탈착 시 `SW_TABLET_MODE=1`(터치/태블릿 모드), 장착 시 `SW_TABLET_MODE=0`(키보드/데스크톱 모드)를 `/dev/uinput`으로 발행 |
| [build.sh](build.sh) | 호스트 크로스 빌드 스크립트 | NDK r27b `aarch64-linux-android35-clang` (`-O2 -Wall -Wextra -Werror -Wpedantic -Wl,-z,max-page-size=65536`)로 AArch64 PIE 바이너리 생성 및 ELF 헤더/정렬 검증 |
| [gb-tb710fu-tablet-mode-bridge.rc](gb-tb710fu-tablet-mode-bridge.rc) | `/system_ext/etc/init/gb-tb710fu-tablet-mode-bridge.rc` (`0644 root:root`) | `class main`, 비특권 `user uhid` / `group uhid` 서비스 정의 (`seclabel u:r:gb_tablet_mode_bridge:s0`) |
| [gb-tb710fu-tablet-mode-bridge.cil](gb-tb710fu-tablet-mode-bridge.cil) | `/system_ext/etc/selinux/system_ext_sepolicy.cil` 끝에 추가 | 최소 권한 SELinux 정책 (`uhid_device`, `netlink_kobject_uevent_socket`, `sysfs:dir search`, `sysfs_kb:{dir,file} read`). `secilc -N -m -M true -G -c 33` 및 strict `neverallow` 통과 확인 |
| [gb-tb710fu-tablet-mode-bridge.file_contexts](gb-tb710fu-tablet-mode-bridge.file_contexts) | `/system_ext/etc/selinux/system_ext_file_contexts` 끝에 추가 | `/system_ext/bin/gb_tablet_mode_bridge` → `gb_tablet_mode_bridge_exec` 라벨링 |

## 빌드

```sh
chmod +x patches/tb710fu/opt/tablet-mode/build.sh
patches/tb710fu/opt/tablet-mode/build.sh /tmp/gb_tablet_mode_bridge
```
