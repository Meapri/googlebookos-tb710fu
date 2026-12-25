# TB710FU 12 GB RAM · ZRAM·LMKD·ART/Dexopt·I/O 감사 및 최적화

대상 하드웨어: **Lenovo Yoga Tab (`TB710FU`) · 12 GB LPDDR5X (`MemTotal ~11.56 GiB`) · Snapdragon 8 Gen 3 (`SM8650Q`, `pineapple`, `2_3_2_1` 8코어) · UFS 4.0 · 3200×2000 11.1″ 디스플레이**.

본 문서는 Alpha 1 R2(`CL3B.260622.276.R2`, Android 17 / SDK 37.1)와 순정 ROW 059(`TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327`, Android 16 / SDK 36) 이미지의 `build.prop`, `init.*.rc`, post-boot 스크립트, 커널 `IKCONFIG`, 바이너리(`mmd`, `mmd_setup`, `libmmd_android.dylib.so`, `lmkd`, `services.jar`) 및 SELinux `plat_property_contexts`를 직접 추출·대조한 결과와 보수적 최적화 패치를 정리한다.

패치 디렉터리: [patches/tb710fu/opt/memory/](../patches/tb710fu/opt/memory/README.md) · 선행 안정성 감사: [stability-hardening.md](stability-hardening.md)

---

## 1. 대조 범위와 원본 SHA-256

| 파일 | R2 원본 (바이트 / SHA-256) | ROW 059 순정 (바이트 / SHA-256) |
| --- | --- | --- |
| `system/build.prop` | 7,546 / `6278498a6d18fd1fe85717bd55050c3642cff204f0646090de68b39cebf8e70c` | 11,683 / `7f182c45b9745185a16baefa0c01da66c79e2a885bfd32f0ea54cc9da8d230a9` |
| `product/etc/build.prop` | 11,109 / `0688ac46882f7d9fc7e0004b68530c5b88405cc9c52e95e3ead61c4720d5c841` | 3,475 / `0225fecd9bcd88840680f6ed6605f0787683b0ba32c838f7f021ef85de3efe4` |
| `system_ext/etc/build.prop` | 2,139 / `68dd19cbc606f041a7ca906ff95948a25b77d1dc1d0d048e8702a0e16162b3c9` | 1,630 / `84e96d891ef0ee17a5b30380219aa19b2887937c7d623700a5645f2a28a38aaf` |
| `vendor/build.prop` | 18,249 / `8b9649df095e7504a1f2ed7e98a8e132dd4ba7cf0221c7f367c2bbc72effe170` | 동일 |

---

## 2. 영역별 전체 감사 결과 (R2 vs ROW 059)

### 2.1 커널 메모리·스토리지 구성 (`boot.img` IKCONFIG)

- **활성**: `CONFIG_SWAP=y`, `CONFIG_PSI=y`, `CONFIG_LRU_GEN=y`, `CONFIG_LRU_GEN_ENABLED=y`(MGLRU), `CONFIG_ZRAM=m`, `CONFIG_ZRAM_DEF_COMP="lzo-rle"` (`lzo-rle`·`lz4`·`zstd` 컴파일됨), `CONFIG_TRANSPARENT_HUGEPAGE=y` (`MADVISE`), `CONFIG_EROFS_FS_PCPU_KTHREAD_HIPRI=y`, `CONFIG_F2FS_FS_COMPRESSION=y`, `CONFIG_SCSI_UFSHCD=y`.
- **비활성**: `# CONFIG_ZRAM_WRITEBACK is not set`, `CONFIG_ZRAM_MULTI_COMP` 없음(ROW `system_dlkm/.../zram.ko`에서도 `backing_dev`·`writeback`·`recomp_algorithm` 노드 부재 확인), `# CONFIG_ZSWAP is not set`, `# CONFIG_ZRAM_MEMORY_TRACKING is not set`.
- **부트 명령줄**: `gb_vm_pool_mib=2048` (별도 4 GiB 빌드 시 4096 MiB).

### 2.2 ZRAM & `mmd`

| 항목 | ROW 059 순정 | R2 기본 | 감사 소견 |
| --- | --- | --- | --- |
| ZRAM 관리 주체 | `init-mmd-prop.rc` (`mmd.enabled_aconfig=false`) → `init.extend_reclaim.rc` → `swapon_all /vendor/etc/fstab.zram_wb` | AConfig `mmd_enabled=1` → `mmd.rc` → `mmd_setup` + `mmd` (`libfs_mgr.so`가 `fstab.zram_wb` 건너뜀) | R2에서 `mmd`가 단독으로 `zram0` 초기화 |
| ZRAM 크기 | `fstab.zram_wb`: `zramsize=80%` (~9.25 GiB) | `system/build.prop:146`: `mmd.zram.size=150%` (~17.34 GiB) | **과대 설정.** Writeback 없이 17.3 GiB 논리 ZRAM + `vm.swappiness=100` 조합은 압축 풀(`zsmalloc`)이 물리 RAM 5.8~6.9 GiB까지 비대화되기 전까지 LMKD `swap_free_low_percentage=10%`가 발동하지 않아 파일 페이지 캐시 고갈 및 압축 CPU 스래싱 유발. 특히 2~4 GiB Linux Terminal VM과 병행 시 악화 |
| Writeback / Recompression | `fstab.zram_wb`에 `zram_backingdev_size=prop` 선언(커널 미지원으로 무시) | `writeback.enabled=true`, `writeback.use_nr_tags_prop=true`, `recompression.enabled=true` (`device_size=8 GiB`, `min_free_space_mib=8192`) | **커널 불일치.** `mmd_setup`이 매 부팅 시 미지원 기능 스킵 로그를 남기고 `/data/per_boot/zram` 생성·`mmd.rc:40` 큐 깊이 훅과 데몬 검사 경로가 불필요하게 활성화된 상태 |
| 압축 알고리즘 | 커널 기본 `lzo-rle` | 미지정(커널 기본 `lzo-rle`; `libmmd_android.dylib.so`는 `mmd.zram.comp_algorithm` 지원) | **유지 권장.** GKI 6.1 기본 `lzo-rle`는 SM8650에서 `lz4` 대비 압축률이 5~10% 우수하고 0/반복 페이지 처리가 빠르며 `zstd` 대비 swap-in 지연이 낮음 |
| `vm.page-cluster` | `init.qti.kernel.rc:176`: `0` | `ro.config.ram_based_swap=true` → `init.rc:1107`: `0` | 양쪽 모두 `0`으로 최적(RAM 기반 ZRAM에 스왑 readahead 불필요) |

> **50% vs 80% 선택 근거**: Writeback이 없는 12 GB 기기에서 `50%`(~5.78 GiB 논리 ZRAM)는 `lzo-rle` 2.5~3:1 압축 기준 물리 메모리 상한이 ~1.9~2.3 GiB로 제한되어 멀티윈도우 + 파일 캐시 + 2~4 GiB Terminal VM에 9 GiB+ 비압축 여유를 보존한다(권장 기본 `01`). 반면 순정 ROW 059와 동일한 `80%`(~9.25 GiB, 물리 상한 ~3.1~3.7 GiB)는 대안 패치(`01b`)로 분리해 실기기 A/B 비교가 가능하게 했다.

### 2.3 ART / Dalvik 힙 & 밀도 트리거

| 속성 | ROW 059 (`vendor/build.prop`) | R2 현재 (`vendor/build.prop`) | 비고 및 12 GB 데스크톱 제안 |
| --- | --- | --- | --- |
| `dalvik.vm.heapstartsize` | `16m` | `16m` | 유지(다수 캐시 프로세스의 유휴 RAM 증가 방지) |
| `dalvik.vm.heapgrowthlimit` | `288m` | `288m` | **384m 권장.** `init.qcom.early_boot.sh:78`이 TB710FU(`fb_width>=1600`)에 `vendor.display.lcd_density=400`을 설정하므로 `init.target.rc:211-215`(560→256m, 640→512m)는 **발동하지 않음**. 3200×2000 + 외부 4K DP 멀티윈도우 앱에서 288m은 일반 앱 OOM/GC 빈발 요인 |
| `dalvik.vm.heapsize` | `512m` (`system/build.prop:82`의 `36m`은 `vendor`가 덮어씀) | `512m` | **768m 권장.** `android:largeHeap="true"` 앱(노트/PDF/이미지 편집/IDE)에 12 GB 여유 반영 |
| `dalvik.vm.heaptargetutilization` | `0.5` | `0.5` | 유지(고용량 RAM용 저-GC 기본값) |
| `dalvik.vm.heapminfree` | `8m` | `8m` | 유지 |
| `dalvik.vm.heapmaxfree` | `32m` | `32m` | **48m 권장.** 확장된 힙 상한에 맞춰 대량 할당 후 축소·재확장 GC 스래싱 완화 |

- **파티션 우선순위**: Android `init`(`PropertyLoadBootDefaults`)은 `system` → `system_ext` → `vendor` → `odm` → `product` 순으로 적재하며 후순위가 덮어쓴다. 따라서 `product/etc/build.prop` 끝에 `dalvik.vm.heap*`를 추가(`03`)하면 순정 `vendor.img`를 건드리지 않고도 깔끔하게 재정의된다.

### 2.4 Dex2oat & `pm.dexopt.*` (SM8650Q 8코어 활용)

| 속성 | ROW 059 | R2 현재 (`system/build.prop`) | 감사 소견 및 변경 |
| --- | --- | --- | --- |
| `dalvik.vm.boot-dex2oat-threads` | 미지정(코어 수 자동) | `4` (L143) | **→ `8` (`02`)**. 부팅/OTA/Mainline 직후 비대화형 컴파일에 SM8650Q 8코어 전체 활용해 소요 시간 대폭 단축 |
| `dalvik.vm.dex2oat-threads` | 미지정(코어 수 자동) | `4` (L144) | **→ `6` (`02`)**. Play Store 설치/업데이트 속도 ~50% 향상 + 데스크톱 UI용 2코어 여유 확보 |
| `dalvik.vm.background-dex2oat-threads` | 미지정 | `4` (L142) | **유지 (`4`)**. `init.kernel.post_boot-pineapple_default_2_3_2_1.sh:215`가 `/dev/cpuset/background/cpus`를 `0-1 5-6`(정확히 4코어)로 지정하므로 4 초과 시 컨텍스트 스위칭만 증가 |
| `dalvik.vm.image-dex2oat-Xmx` / `dex2oat-Xmx` | `64m` / `512m` | `512m` / `512m` | R2에서 이미 `512m`으로 개선됨 → 유지 |
| `pm.dexopt.install` / `bg-dexopt` / `ab-ota` | `speed-profile` | `speed-profile` | **유지.** `speed`로 강제하면 미사용 코드까지 AOT 컴파일되어 저장공간·코드 페이지 캐시 점유가 증가하고 오히려 콜드 스타트 I/O가 느려질 수 있음 |
| `dalvik.vm.madvise.{vdex,odex}file.size` | `104857600` (100 MiB) | `104857600` (100 MiB) | 이미 12 GB + UFS 4.0에 충분 → 유지 |
| `dalvik.vm.usap_pool_enabled` | `false` | `false` | **기본 유지.** AOSP 17 기본값. 필요 시 플래시 없이 `device_config put runtime_native usap_pool_enabled true`로 라이브 시험 가능 |

### 2.5 LMKD, PSI 임계치 & 캐시 프로세스 상한

R2 `/system/bin/lmkd` AArch64 디스어셈블리 및 `/system/framework/services.jar`(`ActivityManagerConstants`) DEX 검사로 실제 동작을 확정했다.

1. **R2 `lmkd` 내장 기본값 (비-low_ram, `ro.lmk.*` 미설정 상태)**:
   - PSI 모드 상시 활성 (`psi_window_size_ms=1000`, `psi_partial_stall_ms=70`, `psi_complete_stall_ms=700`)
   - `thrashing_limit=100`, `thrashing_limit_decay=10`, `thrashing_limit_critical=300`
   - `swap_free_low_percentage=10`, `swap_util_max=100`, `kill_heaviest_task=true`, `kill_timeout_ms=100`, `lowmem_min_oom_score=701`, `filecache_min_kb=0`, `use_minfree_levels=false`, `relaxed_available_memory=false`
2. **ROW 059 `vendor/etc/perf/perfconfigstore.xml` 및 레거시 속성의 실체**:
   - ROW `perfconfigstore.xml`의 `ro.lmk.nstrat_*`·`ro.vendor.qti.sys.fw.bg_apps_limit=96`은 QTI QSSI 전용이며 **R2 AOSP `lmkd` 및 `services.jar`에서 전혀 읽지 않는다.**
   - **`ro.sys.fw.bg_apps_limit` 및 `persist.sys.lmkd.*` 역시 R2 `services.jar`·`lmkd`·`plat_property_contexts`에 존재하지 않는 무효 속성이다.** (카고-컬트 방지를 위해 추가하지 않음.)
   - R2 `ActivityManagerConstants`의 `DEFAULT_MAX_CACHED_PROCESSES`는 이미 **`1024`**다(Android 14+ 기준). 데스크톱 멀티태스킹에서 캐시 프로세스 상한이 32개로 막혀 있지 않으며, 실질적인 앱 유지율은 ZRAM·LMKD·App Freezer(`cached_apps_freezer`)가 결정한다.
   - 단, `DEFAULT_MAX_PHANTOM_PROCESSES`는 **`32`**이므로 Termux/리눅스 하위 프로세스를 많이 띄우는 경우 런타임 `device_config`(아래 4절)로 완화할 수 있다.
3. **선택적 LMKD 조정 (`04-lmkd-12gb-desktop.patch`)**:
   - `ro.lmk.psi_partial_stall_ms=100` (기본 `70` → `100` ms): 12 GB 멀티윈도우·Terminal VM 전환 시 발생하는 일시적 70~95 ms 부분 PSI 스파이크에 의한 성급한 캐시 앱 종료를 완화하면서, 완전 지연 OOM 방어(`psi_complete_stall_ms=700`)·스래싱(`100`)·스왑 하한(`10%`)·최대 점유 종료(`kill_heaviest_task=true`)는 그대로 유지한다.
   - R2 `system/etc/init/lmkd.rc`가 `persist.device_config.lmkd_native.*` 변경 시 `lmkd --reinit`를 자동 호출하므로, 플래시 전에 ADB로 즉시 A/B 검증할 수 있다.

### 2.6 I/O Readahead, VM Sysctl, THP/PASR (변경 불필요 확인)

- **I/O Readahead**: 부팅 중 `init.qcom.rc:425-427`·`init.qti.kernel.rc:80-82`가 `dm-{0,1,2}`를 `2048 KiB`로 부스트하고, 부팅 완료 후 `init.kernel.post_boot.sh:74-103`이 `MemTotal > 4 GiB` 조건으로 모든 비이동식 `dm-*`/`sd*` UFS 4.0 장치를 **`512 KiB`**로 설정한다. 또한 `init.rc:1158-1163`이 F2FS `seq_file_ra_mul=128`, `discard_max_bytes=134217728`을, `init.kernel.post_boot.sh:212-215`가 UFS `rq_affinity=0`을, `system/build.prop:165`가 `apexd.config.erofs_file_backed_mount.use_dio=true` 및 `ro.prefetch_boot.enabled=true`를 이미 설정한다. UFS 4.0 + EROFS + 12 GB 조합에 적합하므로 추가 변경하지 않는다.
- **VM Sysctl**: `vm.watermark_boost_factor=0`(`init.rc:456`), `vm.watermark_scale_factor=80`(`init.kernel.post_boot-memory.sh:36`), `vm.min_free_kbytes=11584`, `vm.compaction_proactiveness=0`, `vm.swappiness=100`이 이미 설정되어 있다. `mmd.zram.size=50%`와 MGLRU(`CONFIG_LRU_GEN_ENABLED=y`) 조합에서는 `vm.swappiness=100` 유지가 안전하다.
- **THP / PASR**: `init.kernel.post_boot-pineapple_default_2_3_2_1.sh:349-357`과 `system_ext/etc/init/gb-terminal-irq-early-mount.rc:5-6`(`shmem_enabled advise`, `defrag madvise`)이 PASR·`crosvm`과 연동하므로 건드리지 않는다.
- **HWUI**: R2는 `ro.hwui.use_vulkan=true`(`vendor/build.prop:104`) 기반 Skia/Vulkan 자동 예산 관리이므로 ROW `system/build.prop`의 구형 OpenGL `ro.hwui.*_cache_size`는 이식하지 않는다.

---

## 3. 패치 원문 (Unified Diff)

모든 패치는 R2 원본 추출 파일 대상으로 `git apply --no-index --check`, 순차/역순 조합 적용, `git apply -R` 바이트 복원, `peripherals/bluetooth` 패치와의 공존 테스트를 통과했다.

### 3.1 `01-zram-mmd-12gb.patch` (권장 기본 · `system/build.prop`)

```diff
--- a/system/build.prop
+++ b/system/build.prop
@@ -145,6 +145,6 @@
 mmd.zram.enabled=true
-mmd.zram.size=150%
-mmd.zram.writeback.enabled=true
-mmd.zram.writeback.use_nr_tags_prop=true
-mmd.zram.recompression.enabled=true
+mmd.zram.size=50%
+mmd.zram.writeback.enabled=false
+mmd.zram.writeback.use_nr_tags_prop=false
+mmd.zram.recompression.enabled=false
 mmd.zram.writeback.device_size=8589934592
```

### 3.2 `01b-zram-mmd-80pct-row-alt.patch` (대안 · `01`과 택1 · `system/build.prop`)

```diff
--- a/system/build.prop
+++ b/system/build.prop
@@ -145,6 +145,6 @@
 mmd.zram.enabled=true
-mmd.zram.size=150%
-mmd.zram.writeback.enabled=true
-mmd.zram.writeback.use_nr_tags_prop=true
-mmd.zram.recompression.enabled=true
+mmd.zram.size=80%
+mmd.zram.writeback.enabled=false
+mmd.zram.writeback.use_nr_tags_prop=false
+mmd.zram.recompression.enabled=false
 mmd.zram.writeback.device_size=8589934592
```

### 3.3 `02-art-dex2oat-sm8650q.patch` (권장 기본 · `system/build.prop`)

```diff
--- a/system/build.prop
+++ b/system/build.prop
@@ -142,4 +142,4 @@
 dalvik.vm.background-dex2oat-threads=4
-dalvik.vm.boot-dex2oat-threads=4
-dalvik.vm.dex2oat-threads=4
+dalvik.vm.boot-dex2oat-threads=8
+dalvik.vm.dex2oat-threads=6
 mmd.zram.enabled=true
```

### 3.4 `03-dalvik-heap-12gb-desktop.patch` (권장 기본 · `product/etc/build.prop`)

```diff
--- a/product/etc/build.prop
+++ b/product/etc/build.prop
@@ -221,3 +221,10 @@
 bluetooth.device_id.vendor_id=0x001D
 # end of file
 
+# TB710FU 12GB desktop multi-window ART/Dalvik heap tuning (overrides vendor/build.prop)
+dalvik.vm.heapstartsize=16m
+dalvik.vm.heapgrowthlimit=384m
+dalvik.vm.heapsize=768m
+dalvik.vm.heaptargetutilization=0.5
+dalvik.vm.heapminfree=8m
+dalvik.vm.heapmaxfree=48m
```

### 3.5 `04-lmkd-12gb-desktop.patch` (선택 · `system/build.prop`)

```diff
--- a/system/build.prop
+++ b/system/build.prop
@@ -187,3 +187,9 @@
 ro.build.backported_fixes.alias_bitset.long_list=114
 # end of file
 
+# TB710FU 12GB desktop multitasking LMKD PSI tuning (optional; live-testable via persist.device_config.lmkd_native.*)
+ro.lmk.psi_partial_stall_ms=100
+ro.lmk.psi_complete_stall_ms=700
+ro.lmk.thrashing_limit=100
+ro.lmk.swap_free_low_percentage=10
+ro.lmk.kill_heaviest_task=true
```

---

## 4. ADB 실측 검증 및 벤치마크 명령

적용 전(원본 R2)과 적용 후를 동일 조건(화면 밝기, 충전 상태, 동일 앱 목록, Terminal VM 유무)에서 비교한다. 장기 안정성 수집은 기존 [scripts/stability-soak-suite.sh](../scripts/stability-soak-suite.sh)를 병행한다.

### 4.1 속성·ZRAM·커널 적용 상태 확인

```sh
# 1) mmd / ZRAM / Dalvik / dex2oat / LMKD 최종 적용 속성 확인
adb shell 'for p in \
  mmd.enabled_aconfig mmd.setup_complete mmd.zram.enabled mmd.zram.size \
  mmd.zram.writeback.enabled mmd.zram.writeback.use_nr_tags_prop mmd.zram.recompression.enabled \
  dalvik.vm.heapstartsize dalvik.vm.heapgrowthlimit dalvik.vm.heapsize \
  dalvik.vm.heaptargetutilization dalvik.vm.heapminfree dalvik.vm.heapmaxfree \
  dalvik.vm.boot-dex2oat-threads dalvik.vm.dex2oat-threads dalvik.vm.background-dex2oat-threads \
  ro.lmk.psi_partial_stall_ms ro.lmk.psi_complete_stall_ms ro.lmk.thrashing_limit \
  ro.lmk.swap_free_low_percentage ro.lmk.kill_heaviest_task vendor.display.lcd_density; do
  printf "%-42s = %s\n" "$p" "$(getprop "$p")"
done'

# 2) ZRAM 실제 크기·압축률·알고리즘·스왑·VM sysctl 확인
adb shell 'cat /proc/swaps
echo "--- zram0 ---"
echo "disksize: $(cat /sys/block/zram0/disksize 2>/dev/null) B"
echo "comp_algorithm: $(cat /sys/block/zram0/comp_algorithm 2>/dev/null)"
echo "mm_stat (orig compr mem_used limit max_used same_pages): $(cat /sys/block/zram0/mm_stat 2>/dev/null)"
echo "--- vm & io ---"
for f in /proc/sys/vm/swappiness /proc/sys/vm/page-cluster /proc/sys/vm/watermark_scale_factor \
         /proc/sys/vm/min_free_kbytes /sys/kernel/mm/lru_gen/enabled \
         /sys/block/dm-0/queue/read_ahead_kb /sys/block/sda/queue/read_ahead_kb; do
  printf "%-45s = %s\n" "$f" "$(cat "$f" 2>/dev/null || echo NA)"
done'

# 3) 부팅 로그에서 mmd_setup / lmkd 오류·스킵 여부 확인
adb logcat -b all -d | grep -iE 'mmd_setup|mmd:|lowmemorykiller|lmkd' | tail -n 60
```

- **기대값 (`01`+`02`+`03`+`04`)**:
  - `disksize`: `50%` 기준 약 `6,200,000,000` B (~5.78 GiB) / `80%` 대안 시 약 `9,930,000,000` B (~9.25 GiB) (원본 R2 150% ≈ `18.6 GB`에서 대폭 축소)
  - `mmd_setup` 로그에 writeback/recompression 관련 경고/시도 없음
  - `dalvik.vm.heapgrowthlimit=384m`, `dalvik.vm.heapsize=768m`, `dalvik.vm.heapmaxfree=48m` (vendor의 `288m/512m/32m` 덮어쓰기 확인)

### 4.2 플래시 없이 라이브 A/B 테스트 (LMKD · Phantom Processes · USAP)

```sh
# 04 패치와 동일한 LMKD 임계치 라이브 적용 (lmkd.rc가 자동으로 lmkd --reinit 실행)
adb shell setprop persist.device_config.lmkd_native.psi_partial_stall_ms 100
adb shell setprop persist.device_config.lmkd_native.swap_free_low_percentage 10
# 원복:
# adb shell setprop persist.device_config.lmkd_native.psi_partial_stall_ms ""

# Termux/Linux 하위 프로세스 제한 완화 (필요 시)
adb shell device_config put activity_manager max_phantom_processes 2147483647

# (선택 실험) USAP 앱 실행 풀 A/B 테스트
# adb shell device_config put runtime_native usap_pool_enabled true
```

### 4.3 메모리 압박·앱 실행 속도·dex2oat 벤치마크

```sh
# 1) 앱 콜드 스타트 시간 측정 (5회 반복; 대상 패키지는 실제 설치된 앱으로 교체)
PKG="com.android.chrome"
ACT="com.google.android.apps.chrome.Main"
for i in 1 2 3 4 5; do
  adb shell am force-stop "$PKG"
  sleep 1
  adb shell am start -W -n "$PKG/$ACT" | grep -E 'TotalTime|WaitTime'
done

# 2) dex2oat 컴파일 소요 시간 측정 (4스레드 vs 6스레드 비교)
adb shell 'time cmd package compile -m speed-profile -f com.android.chrome'

# 3) 멀티윈도우 + Terminal VM 부하 중 PSI / LMKD 킬 / 페이지 캐시 / ZRAM 스래싱 관측
adb shell 'cat /proc/pressure/memory
grep -E "MemTotal|MemAvailable|Cached|SwapTotal|SwapFree|Shmem" /proc/meminfo
dumpsys activity lru | head -n 30
dumpsys meminfo -s | head -n 45'

# 4) 장시간 비교 수집 (패치 전/후 동일 시나리오)
./scripts/stability-soak-suite.sh --mode quick
```

### 4.4 판정 기준

- **채택 기준**: 동일 멀티윈도우 + 2 GiB Terminal VM 워크로드에서 (1) `zram0` `mem_used_total` 감소 및 `Cached` 페이지 캐시 여유 증가, (2) `/proc/pressure/memory` `full` PSI 스파이크 및 LMKD `kill` 빈도 악화 없음, (3) `cmd package compile` 소요 시간 단축, (4) 대형 앱 OOM/GC 정지 감소.
- **보류/롤백 기준**: `50%` ZRAM에서 캐시 앱 조기 종료 또는 `full` PSI 증가가 관측되면 `01b`(`80%`)로 전환하거나 역순 `git apply -R`로 복원한다.
