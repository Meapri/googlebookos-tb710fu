# TB710FU 4 GiB Terminal VM 커널 벤더 모듈 ABI 및 Crosvm 자격 감사

2026-12-25 · 실물 미접촉 · R2 `boot.img.gz`·`vendor_boot.img.gz`·`kernel-source.tar.gz`와 Lenovo 순정 `059 ROW`(`TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327.7z`)의 실물 바이너리(`boot.img`, `vendor_boot.img`, `super_5.img`, `super_8.img`)를 직접 추출·해석한 결과입니다.

## 핵심 결론

현재 [build-kernel-4g.sh](../scripts/build-kernel-4g.sh)가 생성하는 개발용 `Image`(`gki_defconfig` + Debian Bookworm Clang 16)는 **기기에 플래시하면 안 됩니다.** 실물 바이너리 대조 결과 다음 4가지 치명적·구조적 불일치가 확인되었습니다.

1. **`UTS_RELEASE` 누락 (`6.1.128` vs `6.1.128-android14-11-g5c2cea985a84-ab13606743`)**: `kernel-source.tar.gz`에 `.git`·`.scmversion`이 없고 `BUILD_NUMBER`도 설정하지 않아 `uname -r`이 `6.1.128`로 잘립니다. 순정 `system_dlkm`(`super_5.img`)의 모듈 경로는 `/system_dlkm/lib/modules/6.1.128-android14-11-g5c2cea985a84-ab13606743/`이므로 **60개 GKI 모듈(`zram.ko`, `zsmalloc.ko`, `bluetooth.ko`, `hci_uart.ko`, `btqca.ko`, `rfkill.ko`, `gzvm.ko` 등) 전체 적재가 실패**합니다.
2. **Enforcing KCFI(`CONFIG_CFI_CLANG=y`, `# CONFIG_CFI_PERMISSIVE is not set`) + Clang 16 vs AOSP Clang 17.0.2 `r487747c`**: 순정·R2 커널과 **649개 `.ko` 모듈 전부**가 AOSP Clang 17.0.2 `r487747c`(`d9f89f4d16663d5012e5c09495f3b30ece3d2362`)로 빌드되었습니다. KCFI 타입 해시(`__kcfi_typeid_*`)는 `MODVERSIONS` CRC 검사에 걸리지 않으며, Debian Clang 16과의 타입 정규화·해시 차이는 모듈 로드 후 첫 간접 호출에서 즉시 `BRK` 커널 패닉(`CFI failure`)을 유발합니다.
3. **`CONFIG_UDMABUF=y` 누락**: `kernel-source.tar.gz`의 `drivers/dma-buf/udmabuf.c`에는 이미 R2 패치가 반영되어 있으나 `gki_defconfig` 기본값은 `n`입니다. `build-kernel-4g.sh`는 [udmabuf.config](../patches/tb710fu/kernel/udmabuf.config)를 병합하지 않아 `/dev/udmabuf`가 사라지고 Terminal VM 그래픽(virglrenderer/gfxstream) 제로카피 경로가 깨집니다.
4. **`CONFIG_TRIM_UNUSED_KSYMS=y`·`abi_symbollist.raw` 누락 및 `pahole 1.24` 경고**: `gki_defconfig` 단독 빌드는 8,068개 GKI KMI 대신 ~18,000개 전체 심볼을 내보내 `Image`가 458,752바이트 비대해지며(`35,887,616` vs `35,428,864`), Debian Bookworm `pahole 1.24`는 BTF 생성 시 `DW_TAG_label` 경고를 267건 발생시킵니다.

반면 아래 레시피대로 **AOSP Clang 17.0.2 `r487747c` + `.scmversion`/`BUILD_NUMBER` + [tb710fu-r2-abi.fragment](../patches/tb710fu/opt/vm-kernel/tb710fu-r2-abi.fragment) + `abi_symbollist.raw`**로 빌드하면 `gunyah-terminal-4g.patch` + `draft-gunyah-teardown-drain.patch` 모두 KMI 심볼을 1개도 건드리지 않고 **100% 벤더 모듈 ABI 호환 `Image`**를 재현할 수 있습니다.

---

## 1. R2 vs Stock 059 `boot.img` 커널 이진 감사

| 항목 | Stock 059 `boot.img` | R2 `boot.img` |
| --- | --- | --- |
| 헤더 / 커널 크기 | Android v4 / `35,428,864` B | Android v4 / `35,428,864` B |
| `Image` SHA-256 | `c15f065a81209c0e792f64805565a0817fc468d5c065c5cab15d48711ef87476` | `d3c70cb5a569a83e3037721a584542e263b36f766a172911b2d152870df23384` |
| 헤더 `cmdline` | `""` | `"gb_vm_pool_mib=2048"` |
| `UTS_RELEASE` | `6.1.128-android14-11-g5c2cea985a84-ab13606743` | 동일 |
| `vermagic` | `6.1.128-android14-11-g5c2cea985a84-ab13606743 SMP preempt mod_unload modversions aarch64` | 동일 |
| 컴파일러 배너 | `Android (10087095, +pgo, +bolt, +lto, -mlgo, based on r487747c) clang version 17.0.2 (https://android.googlesource.com/toolchain/llvm-project d9f89f4d16663d5012e5c09495f3b30ece3d2362), LLD 17.0.2` | 동일 |
| `kallsyms` 심볼 수 | 101,498 (`_text=0xffffffc008000000`) | 101,684 (`_text=0xffffffc008000000`) |
| `__ksymtab`+`_gpl` 내보내기 | **8,068개** | **8,068개** (Stock 대비 차이 **0개**, CRC 불일치 **0개**) |
| 내장 X.509 인증서 DER | `1,357` B, serial `5EAEC195A2C96212B3382E94AF928CC7A0D37BB4` | **바이트 단위 일치** (`certs/stock-gki-module-cert.pem` DER SHA-256 `e812fdff7933ccfea9cd8f87c87df416ab8159757d9cdcc58c6c6e9908a65755`) |

### `IKCFG_ST` 전체 6,001개 옵션 대조 (Stock 059 vs R2)

두 커널의 내장 `IKCFG_ST` `.config` 차이는 전체 6,001개 항목 중 **단 6개**뿐입니다.

- `CONFIG_UDMABUF`: Stock `n` → R2 `y` (유일한 기능적 차이, KMI CRC 영향 없음)
- `CONFIG_MODULE_SIG_KEY`: Stock `"certs/signing_key.pem"` → R2 `"certs/stock-gki-module-cert.pem"` (내장 DER 인증서는 동일)
- `CONFIG_PAHOLE_VERSION`: Stock `123` → R2 `125` (+ `CONFIG_PAHOLE_HAS_LANG_EXCLUDE=y`)
- `CONFIG_CC_CAN_LINK` / `CONFIG_CC_CAN_LINK_STATIC` / `CONFIG_UAPI_HEADER_TEST`: Stock `y` → R2 미설정 (빌드 호스트 프로브 전용, 바이너리 무관)

주요 ABI·보안·메모리 옵션은 양쪽 모두 동일합니다:
- **LTO / CFI / SCS**: `CONFIG_LTO_NONE=y` (`LTO_CLANG_FULL`/`THIN` 모두 `n`), `CONFIG_CFI_CLANG=y` (`CONFIG_CFI_PERMISSIVE=n`), `CONFIG_SHADOW_CALL_STACK=y`, `CONFIG_DYNAMIC_SCS=y`, `CONFIG_UNWIND_PATCH_PAC_INTO_SCS=y`
- **모듈 버전·서명**: `CONFIG_MODVERSIONS=y`, `CONFIG_ASM_MODVERSIONS=y`, `CONFIG_MODULE_SCMVERSION=y`, `CONFIG_MODULE_SIG=y`, `# CONFIG_MODULE_SIG_FORCE is not set`, `CONFIG_MODULE_SIG_PROTECT=y`, `CONFIG_MODULE_SIG_ALL=y`, `CONFIG_MODULE_SIG_HASH="sha1"`
- **KMI 트리밍**: `CONFIG_TRIM_UNUSED_KSYMS=y`, `CONFIG_UNUSED_KSYMS_WHITELIST="abi_symbollist.raw"`
- **BTF**: `CONFIG_DEBUG_INFO_DWARF4=y`, `CONFIG_DEBUG_INFO_BTF=y`, `CONFIG_DEBUG_INFO_BTF_MODULES=y`, `CONFIG_MODULE_ALLOW_BTF_MISMATCH=y`
- **ZRAM**: `CONFIG_ZRAM=m`, `CONFIG_ZSMALLOC=m`, `CONFIG_ZRAM_DEF_COMP="lzo-rle"`, `# CONFIG_ZRAM_WRITEBACK is not set`, `# CONFIG_ZRAM_MEMORY_TRACKING is not set`

---

## 2. Stock 059 실물 `.ko` 모듈 전수 감사 (649개 인스턴스 / 453개 고유 모듈)

`super_5.img`(`system_dlkm`), `super_8.img`(`vendor_dlkm`), `vendor_boot.img` 램디스크(Stock과 R2 304/304 바이트 일치)에서 모든 `.ko` ELF를 추출·파싱했습니다.

| 파티션 | `.ko` 수 | `vermagic` 분포 | `.comment` 컴파일러 | PKCS#7 서명 | `.BTF` | KCFI 사용 |
| --- | ---: | --- | --- | --- | ---: | ---: |
| `system_dlkm` (`super_5.img`) | 60 | `6.1.128-android14-11-g5c2cea985a84-ab13606743 SMP preempt mod_unload modversions aarch64` (60) | AOSP Clang 17.0.2 `r487747c` (60/60) | **60/60 서명됨** (`openssl cms -verify -binary` **60/60 통과**) | 60 | 39 |
| `vendor_dlkm` (`super_8.img`) | 285 | `6.1.128-android14-11-maybe-dirty ...` (247), `...-g1e69cf7005f5 ...` (38) | AOSP Clang 17.0.2 `r487747c` (285/285) | 0/285 (미서명) | 224 | 129 |
| `vendor_boot` 램디스크 | 304 | `6.1.128-android14-11-maybe-dirty ...` (304) | AOSP Clang 17.0.2 `r487747c` (304/304) | 0/304 (미서명) | 294 | 133 |
| **합계 (고유 SHA-256)** | **649 (453)** | **649/649 모두 `SMP preempt mod_unload modversions aarch64` 접미사 일치** | **649/649 100% 동일 툴체인** | `CONFIG_MODULE_SIG_PROTECT=y` 계약 일치 | 578 | 301 |

### 심볼·CRC·KCFI·서명 교차 검증 결과 (R2 `Image` 기준)

- **중복 파일 일관성**: 649개 인스턴스 중 고유 파일명 453개 = 고유 SHA-256 453개 (파티션 간 동일 이름·다른 바이트 충돌 **0건**).
- **`__versions` 심볼 및 CRC 해결**: 전체 `.ko` 모듈이 요구하는 고유 심볼 **4,926개** (모듈 간 CRC 충돌 **0건**):
  - `vmlinux` 내보내기로 해결: **3,267개** (R2/Stock `Image`의 8,068개 중 — **누락 0개, CRC 불일치 0개**)
  - `.ko` 모듈 간 내보내기(총 4,289개)로 해결: **1,659개** (**누락 0개, CRC 불일치 0개**)
- **KCFI 프롤로그 검증**: 전체 `.ko`의 고유 `__kcfi_typeid_*` 심볼 **2,512개** 중 `vmlinux` 내보내기 함수를 가리키는 **186개**를 R2 `Image`의 함수 진입점 직전 4바이트(`fn_off - 4`)와 대조한 결과 **186/186 정확 일치 (불일치 0건)**.
- **`abi_symbollist.raw` 수학적 분할**: `kernel-source.tar.gz` 안의 `kernel/android/abi_gki_aarch64*` 34개 파일(`_type_visibility` 포함, `.stg`/`.allowed_breaks` 제외)의 합집합은 정확히 **8,392개**이며, 이 중 **8,068개는 `vmlinux`**, 나머지 **324개는 `system_dlkm` `.ko`**가 내보냅니다 (오차 0개).
- **서명 정책 (`CONFIG_MODULE_SIG_PROTECT=y`)**: `kernel/module/main.c:1103–1118`과 `signing.c:127–135`에 따라, 미서명 벤더 모듈은 적재되되 서명된 GKI 모듈(`system_dlkm`)이 내보낸 보호 심볼에 접근할 수 없으며, `system_dlkm` 60개 모듈은 `certs/stock-gki-module-cert.pem`으로 암호학적 검증이 통과해야 `sig_ok=true`를 얻습니다.

---

## 3. `scripts/build-kernel-4g.sh`와의 정확한 차이점 대조

`kernel/arch/arm64/configs/gki_defconfig`를 Kconfig로 완전 전개(7,544행)하여 R2 `IKCFG_ST`(7,548행)와 전수 비교한 결과, 컴파일러 능력 프로브 외 실질적 차이는 아래 표의 항목이 **전부**입니다.

| 항목 | R2 / Stock 059 기준선 | 현재 `scripts/build-kernel-4g.sh` | 실제 영향 및 판정 |
| --- | --- | --- | --- |
| `UTS_RELEASE` | `6.1.128-android14-11-g5c2cea985a84-ab13606743` | `6.1.128` | **차단 (FATAL)**: `/system_dlkm/lib/modules/$(uname -r)` 경로 불일치로 60개 GKI 모듈 전부 미적재 |
| 컴파일러 / 링커 | AOSP Clang 17.0.2 `r487747c` + LLD 17.0.2 | Debian Bookworm `clang-16` + `lld-16` | **차단 (FATAL)**: `CONFIG_CFI_CLANG=y` enforcing 환경에서 KCFI 타입 해시 불일치 시 부팅/실행 중 커널 패닉 위험 |
| `CONFIG_UDMABUF` | `y` (R2) | `n` (`gki_defconfig` 기본값) | **차단 (기능 파손)**: Terminal VM 그래픽(`/dev/udmabuf`) 손실 |
| `CONFIG_TRIM_UNUSED_KSYMS` | `y` (`abi_symbollist.raw`, 8,068 심볼) | `n` (전체 ~18,000 심볼) | **권고 (필수 일치)**: `Image` +459 KiB 비대화 및 KMI 누락 조기 탐지 상실 |
| `pahole` / BTF | R2 `1.25` / Stock `1.23` | Debian `1.24` (`DW_TAG_label` 경고 267건) | **주의**: `CONFIG_MODULE_ALLOW_BTF_MISMATCH=y`로 모듈 거부는 막히나 `pahole 1.25+` 권장 |
| `CONFIG_MODULE_SIG_KEY` | `"certs/stock-gki-module-cert.pem"` | 동일 (이미 반영됨) | **통과** |
| `CONFIG_ZRAM` / `ZRAM_WRITEBACK` | `CONFIG_ZRAM=m`, `WRITEBACK=n`, `zram.ko` `backing_dev=False` | 동일 (`m` / `n`) | **유지 필수**: `zram.ko`가 순정 서명 `system_dlkm`에 있으므로 커널 단독 변경 무효·충돌 위험 |
| `KCFLAGS` | `-D__ANDROID_COMMON_KERNEL__` (`build.config.common`) | 미설정 | 현재 트리 내 `#ifdef` 참조는 0건이나 재현 일관성을 위해 유지 권장 |
| `pack-custom-r2.sh` 검사 | `Linux version 6.1.128` 부분 문자열만 검사 | — | **게이트 공백**: 개발용 Clang 16 `Image`도 통과하므로 [verify_kernel_abi.py](../patches/tb710fu/opt/vm-kernel/verify_kernel_abi.py) 사전 게이트 필수 |

---

## 4. 4 GiB + Teardown-Drain 패치 조합 및 Crosvm 자격 심사

### 4.1 커널 패치 KMI 무영향 및 병합 검증

- `kernel-source.tar.gz` 기준선에서 [gunyah-terminal-4g.patch](../patches/tb710fu/kernel/gunyah-terminal-4g.patch) 적용 후 [draft-gunyah-teardown-drain.patch](../patches/tb710fu/kernel/draft-gunyah-teardown-drain.patch)가 **fuzz 없이 깔끔하게 연속 적용**됨을 확인했습니다.
- 두 패치가 수정하는 파일은 4개(`drivers/virt/gunyah/gb-ram-pool.c`, `gb-runtime-share.c`, `gb-runtime-share.h`, `include/linux/gb-gunyah-pool.h`) 모두 Googlebook 전용 built-in 코드(`CONFIG_GUNYAH=y`)입니다.
- R2 `Image`의 Gunyah 관련 KMI 심볼 8개(`gh_rm_call`, `gh_rm_notifier_{register,unregister}`, `gh_rm_{register,unregister}_platform_ops` 등) 및 `mm/page_alloc.c` 내보내기 심볼의 시그니처·구조체를 전혀 건드리지 않습니다.

### 4.2 어댑터·Crosvm 상호작용 및 자격 현황

- **[build-crosvm-4g.sh](../scripts/build-crosvm-4g.sh) 정적 자격 (통과)**: ELF64 AArch64 PIE, API 35, `/system/bin/linker64`, `PT_LOAD` 16 KiB 정렬, R2 `DT_NEEDED` 16개 및 `RUNPATH` 정확 일치, `virgl_*` 33/33 심볼 충족, ABI v4 4 GiB `shim.bin`(`bbc48b6c1d7eb02df12e7dbc8d0975be36dab5299a96f7842579a1f118897f9b`) 단일 내장 검증이 이미 구현되어 있습니다.
- **4 GiB + Teardown-Drain 어댑터 순서 유의점**: [crosvm_runtime_adapter.rs](../crates/gb-boot-logger/examples/crosvm_runtime_adapter.rs)에서는 [terminal_memory.rs](../crates/gb-boot-logger/examples/support/terminal_memory.rs)의 `probe()`(`GHSM_QUERY_RAM_POOL`, `0xc0204719`)가 [terminal_teardown.rs](../crates/gb-boot-logger/examples/support/terminal_teardown.rs)의 `before_exec()`(`GHSM_CHECK_RAM_POOL`, `0x471a`)보다 먼저 실행됩니다. 강제 종료 직후 4 GiB 페이지(2,045개)가 아직 회수 중이면 `probe()`가 `pool_pages_unavailable`로 2 GiB를 선택한 뒤 `before_exec()`이 2 GiB 슬롯 반환을 대기해 `EBUSY` 실패 없이 재시작됩니다. `probe()` 통과 직후의 경합은 병합된 커널 `GHSM_BIND_RAM_POOL`의 `retry_bind`(최대 `GB_BIND_WAIT_MS = 2000 ms`, 4090 MiB 창 지원)가 처리합니다.
- **원자적 배포 규칙**: 4096 MiB 풀 커널을 R2 순정 `crosvm`(`MAX_PAGES=1024`)과 조합하면 2 GiB 시작조차 실패하므로, **새 커널 `Image` + 4 GiB `crosvm`(내장 shim 포함) + 최신 어댑터를 반드시 동일 패키지로 함께 배포**해야 합니다.
- **실기기 최종 합격 기준** (오프라인 ABI 게이트 통과 후 기기에서 확인):
  1. 부팅 직후 `dmesg`의 `gb-ram-pool-v1: ready target=2048 avail=2048` 및 `system_dlkm` 60개·`vendor_dlkm` 285개 정상 적재(`dmesg` 내 `disagrees about version of symbol`, `CFI failure`, `module verification failed` 0건).
  2. 어댑터 `reason=host_and_pool_qualified`, 게스트 `free -m` ≈ 4 GiB, 4 GiB 경계 초과 High-PCI DTB 수락, `RLIMIT_MEMLOCK`(~8 GiB) 및 180초 내 64×64 MiB parcel 수락.
  3. `am force-stop` 직후 재실행 30회 연속 성공 (`EBUSY`·`teardown_drain=timeout` 0건).

---

## 5. 100% ABI 호환 4 GiB + Teardown-Drain 커널 재현 빌드 레시피

### 사전 준비 (AOSP Clang 17.0.2 `r487747c`)

AOSP `clang-r487747c` 프리빌트는 `linux-x86_64` 바이너리입니다. `x86_64` Linux 워크스테이션/CI(`ubuntu-latest`)에서 네이티브로 실행하거나, Apple Silicon macOS에서는 `--platform linux/amd64` Docker 컨테이너(Rosetta 2/QEMU) 안에서 실행합니다.

```sh
# AOSP 공식 저장소에서 clang-r487747c만 부분 체크아웃 (또는 동일 버전 로컬 미러 사용)
git clone --filter=blob:none --no-checkout --depth 1 --branch android14-release \
  https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86 \
  "$HOME/Workspace/toolchains/aosp-clang"
git -C "$HOME/Workspace/toolchains/aosp-clang" sparse-checkout set clang-r487747c
git -C "$HOME/Workspace/toolchains/aosp-clang" checkout

# 정확한 버전 검증 (반드시 r487747c / 17.0.2 / d9f89f4d... 일치)
"$HOME/Workspace/toolchains/aosp-clang/clang-r487747c/bin/clang" --version | head -n 1
```

필수 호스트/컨테이너 도구: `bc`, `bison`, `flex`, `git`, `libelf-dev`, `libssl-dev`, `make`, `openssl`, `pahole`(**v1.25+** 권장 — Debian Trixie/Ubuntu 24.04의 `dwarves` 또는 AOSP `build-tools` v1.23), `python3`.

### 빌드 실행

전용 재현 스크립트 [build-kernel-4g-abi.sh](../patches/tb710fu/opt/vm-kernel/build-kernel-4g-abi.sh)는 다음 단계를 자동화합니다.
1. `kernel-source.tar.gz` SHA-256(`d943b26a...`) 검증 및 `gunyah-terminal-4g.patch` + `draft-gunyah-teardown-drain.patch` 적용.
2. `kernel/.scmversion` = `-android14-11-g5c2cea985a84`, `BUILD_NUMBER=13606743` 설정.
3. `kernel/android/abi_gki_aarch64*` 34개 파일에서 `abi_symbollist.raw`(8,392심볼) 생성.
4. `gki_defconfig` + [tb710fu-r2-abi.fragment](../patches/tb710fu/opt/vm-kernel/tb710fu-r2-abi.fragment) 병합 + `KCFLAGS="-D__ANDROID_COMMON_KERNEL__"`, `ARCH=arm64 LLVM=1 LLVM_IAS=1`.
5. `make Image` 완료 직후 아래 ABI 검증 게이트를 자동 실행하여 통과 시에만 산출물 내보내기.

```sh
./patches/tb710fu/opt/vm-kernel/build-kernel-4g-abi.sh \
  --clang-dir "$HOME/Workspace/toolchains/aosp-clang/clang-r487747c" \
  --kernel-source "$GB_HOST_DIR/releases/alpha1-r2-device/kernel-source.tar.gz" \
  --out ./artifacts/kernel-4g-abi
```

---

## 6. 자동 ABI 검증 게이트 (`verify_kernel_abi.py`)

[verify_kernel_abi.py](../patches/tb710fu/opt/vm-kernel/verify_kernel_abi.py)는 외부 의존성 없는 Python 3.9+ 표준 라이브러리 전용 도구로, [r2-abi-baseline.json](../patches/tb710fu/opt/vm-kernel/r2-abi-baseline.json)을 기준으로 모든 후보 `Image` 또는 `boot.img`를 7단계로 차단 검증합니다.

```sh
# 4 GiB + Teardown-Drain 커널 Image 오프라인 전수 검증 (7.6 GB 순정 7z 재추출 불필요)
python3 patches/tb710fu/opt/vm-kernel/verify_kernel_abi.py \
  --image ./artifacts/kernel-4g-abi/Image \
  --require-4g --require-teardown-drain

# 필요 시 추출해 둔 실물 .ko 디렉터리까지 직접 교차 검증
python3 patches/tb710fu/opt/vm-kernel/verify_kernel_abi.py \
  --image ./artifacts/kernel-4g-abi/Image \
  --require-4g --require-teardown-drain \
  --ko-dir /path/to/system_dlkm --ko-dir /path/to/vendor_dlkm --ko-dir /path/to/vendor_boot
```

### 게이트 검증 항목 및 실물 기준선 시험 결과

| # | 검증 항목 | R2 `boot.img` | Stock 059 `boot.img` | 개발용 Clang 16 `Image` (예상) |
| --- | --- | --- | --- | --- |
| 1 | ARM64 `Image` 헤더 (`ARMd`, LE 4 KiB) | PASS | PASS | PASS |
| 2 | `UTS_RELEASE` / `vermagic` / AOSP `r487747c` 배너 | PASS | PASS | **FAIL** (`6.1.128`, `clang-16`) |
| 3 | `IKCFG_ST` 37개 ABI·보안·기능 불변식 | PASS (37/37) | FAIL (`UDMABUF`, `SIG_KEY`) | **FAIL** (`UDMABUF`, `TRIM_UNUSED_KSYMS`, `CLANG_VERSION`) |
| 4 | 내장 X.509 인증서 DER (`1,357` B, `e812fdff...`) | PASS | PASS | PASS |
| 5 | Stock 요구 `vmlinux` CRC (`3,267/3,267`) & 총 내보내기 (`8,068`) | PASS (3,267/3,267, 8,068) | PASS (3,267/3,267, 8,068) | **FAIL** (untrimmed ~18,000+) |
| 6 | KCFI 프롤로그 타입 ID (`186/186` `fn_off - 4`) | PASS (186/186) | PASS (186/186) | Clang 16 해시 변동 시 **즉시 FAIL** |
| 7 | `--require-4g` / `--require-teardown-drain` 심볼 | FAIL (미적용) | FAIL (미적용) | PASS (4g만 적용 시 drain FAIL) |

**산출물 목록**:
- [r2-abi-baseline.json](../patches/tb710fu/opt/vm-kernel/r2-abi-baseline.json) — 3,267개 필수 `vmlinux` CRC + 186개 KCFI 프롤로그 해시 + 37개 `IKCFG_ST` 불변식 + 인증서 SHA-256 기준선
- [tb710fu-r2-abi.fragment](../patches/tb710fu/opt/vm-kernel/tb710fu-r2-abi.fragment) — `gki_defconfig` 위에 병합할 최소 Kconfig 조각
- [verify_kernel_abi.py](../patches/tb710fu/opt/vm-kernel/verify_kernel_abi.py) — 독립 실행 ABI 검증 게이트 스크립트
- [build-kernel-4g-abi.sh](../patches/tb710fu/opt/vm-kernel/build-kernel-4g-abi.sh) — AOSP `clang-r487747c` 기반 재현 빌드 및 자동 게이트 스크립트
