# TB710FU 12 GB · 메모리·ZRAM·ART·LMKD 최적화 패치

Alpha 1 R2(`googlebookos-tb710fu-alpha1-r2-device-20261021`)의 12 GB RAM(`MemTotal ~11.56 GiB`) + Snapdragon 8 Gen 3(`SM8650Q`, `2_3_2_1` 8코어) + UFS 4.0 환경을 위한 보수적·근거 기반 패치 묶음이다.
상세 감사 결과와 검증 절차는 [docs/opt-memory-12gb.md](../../../../docs/opt-memory-12gb.md)를 참고한다.

## 대상 파일 SHA-256 사전 확인

| 대상 파일 | R2 원본 바이트 | R2 원본 SHA-256 |
| --- | ---: | --- |
| `system/build.prop` | 7,546 | `6278498a6d18fd1fe85717bd55050c3642cff204f0646090de68b39cebf8e70c` |
| `product/etc/build.prop` | 11,109 | `0688ac46882f7d9fc7e0004b68530c5b88405cc9c52e95e3ead61c4720d5c841` |

`vendor` ext4 파티션은 수정하지 않는다. `product/etc/build.prop`이 Android `init`(`PropertyLoadBootDefaults`)에서 `vendor/build.prop` 이후에 적재되어 `dalvik.vm.heap*`를 덮어쓴다.

## 패치 목록

| 패치 | 대상 | 권장 | 내용 |
| --- | --- | --- | --- |
| [01-zram-mmd-12gb.patch](01-zram-mmd-12gb.patch) | `system/build.prop` | 권장 기본 | 커널 미지원 `writeback`/`use_nr_tags_prop`/`recompression` 비활성화 + `mmd.zram.size=50%` (~5.78 GiB) |
| [01b-zram-mmd-80pct-row-alt.patch](01b-zram-mmd-80pct-row-alt.patch) | `system/build.prop` | 대안 (`01`과 택1) | 동일 커널 기능 비활성화 + ROW 059 `fstab.zram_wb`와 동일한 `mmd.zram.size=80%` (~9.25 GiB) |
| [02-art-dex2oat-sm8650q.patch](02-art-dex2oat-sm8650q.patch) | `system/build.prop` | 권장 기본 | `boot-dex2oat-threads=8`, `dex2oat-threads=6` (`background-dex2oat-threads=4`는 `background` cpuset 4코어와 일치하므로 유지) |
| [03-dalvik-heap-12gb-desktop.patch](03-dalvik-heap-12gb-desktop.patch) | `product/etc/build.prop` | 권장 기본 | 데스크톱 멀티윈도우 힙 상향(`heapgrowthlimit=384m`, `heapsize=768m`, `heapmaxfree=48m`; `heapstartsize=16m` 유지) |
| [04-lmkd-12gb-desktop.patch](04-lmkd-12gb-desktop.patch) | `system/build.prop` | 선택(A/B 검증) | PSI 부분 지연 임계치 완화(`psi_partial_stall_ms=100`, `complete=700`, `thrashing_limit=100`, `swap_free_low_percentage=10`, `kill_heaviest_task=true`) |

- `01`과 `01b`는 상호 배타적이다. 그 외 `01`(또는 `01b`), `02`, `03`, `04`는 컨텍스트 충돌 없이 임의 순서로 조합할 수 있다.
- `03`은 `product/etc/build.prop` 파일 끝에 추가되므로 `patches/tb710fu/peripherals/bluetooth/{a2dp,le-profiles,le-offload}.patch`와 충돌하지 않는다.

## 적용 및 롤백 검증

추출한 R2 작업 디렉터리(`system/build.prop`, `product/etc/build.prop` 배치)에서 실행한다.

```sh
# 사전 검사 (권장 기본 세트: 01 + 02 + 03, 선택적으로 04 추가)
git apply --no-index --check /path/to/patches/tb710fu/opt/memory/01-zram-mmd-12gb.patch
git apply --no-index --check /path/to/patches/tb710fu/opt/memory/02-art-dex2oat-sm8650q.patch
git apply --no-index --check /path/to/patches/tb710fu/opt/memory/03-dalvik-heap-12gb-desktop.patch
git apply --no-index --check /path/to/patches/tb710fu/opt/memory/04-lmkd-12gb-desktop.patch

# 적용
git apply --no-index \
  /path/to/patches/tb710fu/opt/memory/01-zram-mmd-12gb.patch \
  /path/to/patches/tb710fu/opt/memory/02-art-dex2oat-sm8650q.patch \
  /path/to/patches/tb710fu/opt/memory/03-dalvik-heap-12gb-desktop.patch \
  /path/to/patches/tb710fu/opt/memory/04-lmkd-12gb-desktop.patch

# 역순 롤백 (원본 바이트 완전 복원)
git apply --no-index -R \
  /path/to/patches/tb710fu/opt/memory/04-lmkd-12gb-desktop.patch \
  /path/to/patches/tb710fu/opt/memory/03-dalvik-heap-12gb-desktop.patch \
  /path/to/patches/tb710fu/opt/memory/02-art-dex2oat-sm8650q.patch \
  /path/to/patches/tb710fu/opt/memory/01-zram-mmd-12gb.patch
```
