# TB710FU 네이티브 크로스 빌드

**개발용 산출물입니다. 4096 MiB 풀을 켠 커널부터 설치하면 R2 crosvm은 2048 MiB로도 Terminal을 시작하지 못합니다.**
새 crosvm과 그 안의 shim, 런타임 어댑터를 먼저 배포하거나 같은 업데이트에 넣으세요.
세 스크립트 모두 기기에 연결하거나 이미지를 플래시하지 않습니다.

| 스크립트 | 검증 대상 | 빌드 결과 |
| --- | --- | --- |
| [build-virglrenderer-android.sh](../scripts/build-virglrenderer-android.sh) | D93까지 12개와 그래픽 초안 1~4, 브리지 헤더 2개 | Android arm64-v8a `libvirglrenderer.so` |
| [build-crosvm-4g.sh](../scripts/build-crosvm-4g.sh) | 선행 패치 17개와 `terminal-4g.patch`, 실제 shim 소스 | Android AArch64 `crosvm`과 내장한 원본 `shim.bin` |
| [build-kernel-4g.sh](../scripts/build-kernel-4g.sh) | R2 커널 파일 4개의 적용 전후 및 복구 해시 | Gunyah 오브젝트 2개 또는 개발용 ARM64 `Image` |

## 실행

저장소 루트에서 실행합니다. Mac에서 Bash, Python 3.9 이상, Git, tar, curl을 사용했습니다.
렌더러에는 로컬 Git 객체와 Android NDK r27b가 필요합니다. crosvm은 NDK에 더해 SDK Build Tools 35.0.0의 `aidl`,
Linux ARM64 Docker와 R2 이미지 2개가 필요합니다. 커널 빌드도 Linux ARM64 Docker를 씁니다.
시험 환경은 Apple Silicon, Docker VM 메모리 약 6 GiB였습니다. Docker에 빈 공간을 충분히 확보하세요.
빌드 입력은 tar로 보내므로 Colima의 호스트 공유 경로 설정은 필요 없습니다.

```sh
set -eu
export GB_HOST_DIR="$HOME/Workspace/personal/tb710fu-assets"
export ANDROID_SDK_ROOT="$HOME/Library/Android/sdk"
export ANDROID_NDK_HOME="$ANDROID_SDK_ROOT/ndk/27.1.12297006"
export VIRGL_REPO="$HOME/Workspace/external/Droid-VM/virglrenderer"
release="$GB_HOST_DIR/releases/alpha1-r2-device"
run=$(mktemp -d)

./scripts/build-virglrenderer-android.sh --verify-patches
./scripts/build-crosvm-4g.sh --verify-patches
./scripts/build-kernel-4g.sh --verify-patches --kernel-source "$release/kernel-source.tar.gz"

./scripts/build-virglrenderer-android.sh --build --out "$run/renderer"
./scripts/build-crosvm-4g.sh --build --release-dir "$release" \
  --renderer "$run/renderer/libvirglrenderer.so" --out "$run/vmm"
GB_KERNEL_JOBS=2 ./scripts/build-kernel-4g.sh --compile-check --out "$run/objects"

for dir in renderer vmm objects; do
  (cd "$run/$dir" && shasum -a 256 -c SHA256SUMS) || exit 1
done
printf '%s\n' "$run"
```

`--build`에서 패치를 다시 검증합니다. 출력 폴더는 새 경로나 빈 폴더를 쓰세요.
렌더러와 VMM은 각각 `readelf.txt`와 `SHA256SUMS`를 남깁니다. 기본 출력은
`artifacts/virglrenderer-android`와 `artifacts/crosvm-4g`입니다. 병렬 작업 수는 `GB_VIRGL_JOBS`와
`GB_CROSVM_JOBS`로 조절합니다. `--ndk`에는 NDK 루트, `--aidl`에는 실행 파일을 지정합니다.

- 렌더러의 `--verify-patches`는 오프라인입니다. `--virgl-repo`로 체크아웃 위치를 지정할 수 있습니다.
  `--build --deps DIR`은 아래 AOSP 버전의 `libepoxy.tar.gz`와 디코딩된 `xf86drm.h`를 읽습니다.
  `--crosvm FILE`을 추가하면 해당 Android 런타임 VMM의 import 33개를 새 렌더러의 export와 대조합니다.
- crosvm은 [고정한 원본 tar.gz](https://codeload.github.com/Droid-VM/crosvm/tar.gz/849e05f12d5c8d4c36af8e15763986d242cd43b5)를
  내려받습니다. 같은 파일을 `--source-archive FILE`로 지정하면 패치 검증은 오프라인으로 끝납니다.
  전체 빌드는 추가 소스와 도구, Rust 크레이트를 받기 위해 네트워크를 사용합니다.
  `--renderer`를 생략하면 R2의 `libvirglrenderer.so`와 링크합니다.
- 커널 전체를 링크하려면 `GB_KERNEL_JOBS=4 ./scripts/build-kernel-4g.sh --build-image --out "$run/image"`를
  별도로 실행합니다. [커널 빌드 안내](dev-workflow-macos.md#4-terminal-4-gib-커널-검증과-개발용-image)에서
  배포용 툴체인과 벤더 모듈 조건을 확인하세요.

## 빌드에서 고정하는 입력

### 렌더러

[브리지 명세](../patches/tb710fu/virglrenderer/android-image-bridge.json)의
`718f00f8b0483112f804925cf51576a8cade8046`을 `git archive`로 읽습니다.
[기존 검증 코드](../tests/virglrenderer_drafts/run_tests.py)의 순서대로 플랫폼 6개,
브리지 1개, D93까지 5개, 초안 4개를 적용합니다. 각 단계의 SHA-256을 확인하고 역순으로
되돌린 뒤 빌드할 때만 다시 적용합니다. D91용 quarantine-reaper와 별도 transactional 실험은 제외합니다.

NDK Clang으로 `Android.bp`의 C 파일 72개를 컴파일합니다. 초안이 건드린 C 파일 9개에는
`-Werror`를 적용합니다. AOSP libepoxy의 EGL·GL 디스패치 4개를 함께 링크합니다.
[libepoxy 소스](https://android.googlesource.com/platform/external/libepoxy/+archive/5b950d294475bba2fbb6e8d32f51f125485623f5.tar.gz)의
입력 11개와 [libdrm 헤더](https://android.googlesource.com/platform/external/libdrm/+/36c0832eab0a1c13a5ff1d5a11bf55d7ffec1374/xf86drm.h)의 해시를 검사합니다.
`LOG_PRI`와 `property_get`은 임시 호환 헤더를 거쳐 liblog와 Bionic API를 호출합니다.
링커는 `--no-undefined`와 `-z defs`를 적용합니다. EGL, GLES, Vulkan의 동적 로드와 실제 버퍼 가져오기는 기기에서 확인해야 합니다.

### crosvm과 shim

- `Droid-VM/crosvm`의 `849e05f12d5c8d4c36af8e15763986d242cd43b5`를 사용합니다.
  [4 GiB 명세](../patches/tb710fu/terminal/terminal-4g-source.json)의 패치와 보관 파일 3개를 대조합니다.
  저장소에 사본이 없는 `droidvm-shim/src/main.rs`도 상위 원본, v4 적용 직후, 4 GiB 적용 직후
  해시를 각각 검사합니다. 역적용 뒤 전체 일반 파일의 경로와 내용이 원본과 일치해야 합니다.
- R2의 `system.img.gz`와 `system_ext.img.gz`는 압축 파일 전체의 SHA-256을 먼저 검사합니다.
  컨테이너에서 EROFS를 풀어 `libminijail.so`, `libprocessgroup.so`, `liblog.so` 등 실제 플랫폼 라이브러리와
  private 런타임 라이브러리를 링크합니다. Android 디스플레이는 AVF 소스에 mica v17 패치 2개를 적용하고
  AIDL로 NDK 바인딩을 생성합니다. 플랫폼 `libc++.so`의 `std::__1` ABI를 사용합니다.
- Linux ARM64의 Clang/LLD 16에 NDK r27b의 Android sysroot, compiler-rt, libunwind를 연결합니다.
  Rust 1.100.1의 `aarch64-unknown-none-softfloat`로 shim을 먼저 빌드하고 `objcopy`로 만든
  `hypervisor/src/gunyah/shim.bin`을 같은 트리의 `aarch64-linux-android` crosvm에 내장합니다.
- `cargo --locked`로 빌드하며 VMM과 shim의 `Cargo.toml`, `Cargo.lock`이 그대로인지 확인합니다.
  이 경로는 Android의 Soong 설정을 Cargo로 옮긴 개발 빌드입니다. 상위 코드의 `rand::rng()`는
  잠금 파일의 rand 0.8.5 `thread_rng`를 임시 Rust 라이브러리로 다시 내보내 연결합니다.
  이 포크의 Meson 버전은 0.10.4라서 Linux용 `virglrenderer >= 1.0.0` 탐색과 맞지 않습니다.
  임시 `RUSTC_WRAPPER`가 Android의 세 크레이트에 `virgl_renderer` 설정을 직접 전달하고
  rutabaga의 fence 설정과 `gfxstream_unstable`을 맞춥니다. 실제 렌더러에 링크한 뒤 R2와 심볼을 비교합니다.

## 이번 실행에서 확인한 결과

macOS arm64, NDK `27.1.12297006`, API 35, Docker Linux arm64에서 확인했습니다.
새 스크립트 두 개는 `bash -n`과 ShellCheck 0.9.0을 통과했습니다.
아래 값은 이 환경에서 측정했습니다. 패키지 버전과 빌드 환경이 바뀌면 해시도 달라질 수 있습니다.

| 파일 | 바이트 | SHA-256 |
| --- | ---: | --- |
| `libvirglrenderer.so` | 4,230,744 | `afd875dfe18041c7f16aace04995496d97f90356a21b30dd920ec54d50d620d5` |
| `crosvm` (위 렌더러로 링크) | 11,442,528 | `18661f3fb081881a4e5906cb92ee42d96772c1d9b2818a31cc0a6b2c713004de` |
| `shim.bin` | 13,215 | `bbc48b6c1d7eb02df12e7dbc8d0975be36dab5299a96f7842579a1f118897f9b` |
| `gb-ram-pool.o` | 581,920 | `eba2e86cb6f8676f4b2f30ede47c0d30efead0c725b42160e9b98e5a8b67b032` |
| `gb-runtime-share.o` | 264,624 | `7517a6dd677307a19916fea00f0d940cc242db92c5c696e31fdf81c314bfb47c` |

- **렌더러**는 온라인과 로컬 의존성으로 총 네 번 빌드했고 결과가 바이트 단위로 같았습니다.
  `llvm-readelf`에서 ELF64 AArch64 공유 객체, SONAME `libvirglrenderer.so`, `PT_LOAD` 정렬 16 KiB를 확인했습니다.
  `DT_NEEDED`는 `libc.so`, `libdl.so`, `liblog.so`, `libm.so` 4개입니다.
  헤더의 공개 함수 47/47개를 내보내고 R2 및 새 crosvm이 각각 요구한 33/33개를 제공합니다.
  R2와 비교하면 내부 함수 `virgl_egl_image_from_android_bridge`가 빠지고 복구 관련 함수 등 12개가 추가됐습니다.
- **crosvm**은 ELF64 AArch64 PIE이며 인터프리터는 `/system/bin/linker64`입니다.
  새 렌더러를 지정한 빌드와 기본 R2 렌더러를 쓴 빌드를 각각 새 컨테이너에서 실행했습니다.
  두 실행에서 crosvm, shim, `readelf.txt`가 모두 바이트 단위로 같았습니다.
  렌더러는 동적 라이브러리이므로 어떤 파일을 로드할지는 기기의 설치 경로와 번들에 달려 있습니다.
  `PT_LOAD` 정렬은 16 KiB이고 `DT_NEEDED` 16개 집합과 `RUNPATH`가 R2와 일치했습니다.
  ABI v4 헤더와 shim 전체 바이트열이 실행 파일에 한 번 포함됐습니다.
  컨테이너의 shim 기기 트리 시험 5개, RAM 풀 시험 4개, 메모리 분할 시험 4개가 통과했습니다.
- **심볼 추가 대조**에서는 R2 라이브러리와 NDK API 35의 `libc.so`, `libm.so`, `libdl.so`를 사용했습니다.
  버전이 지정된 심볼까지 비교해 렌더러의 필수 외부 심볼 117/117개와 VMM의 536/536개를 확인했습니다.
  VMM의 선택적 약한 참조 중 `ZSTD_trace_decompress_begin`과 `ZSTD_trace_decompress_end`는 제공되지 않았습니다.
- **커널**은 `--verify-patches`와 `--compile-check`를 실행했습니다. `6.1.128`의 AArch64 오브젝트 두 개와
  `gb_gunyah_pool_info`의 참조·정의를 확인했습니다. 이 실행의 범위에 전체 `Image` 링크와 벤더 모듈 검증은 포함하지 않았습니다.

## 패키징과 실기기 확인 순서

1. **기존 R2 묶음과 부트 이미지를 보관합니다.** [런타임 어댑터](../crates/gb-boot-logger/examples/crosvm_runtime_adapter.rs)가
   선택하는 실제 VMM은 `/system_ext/gb-virt-bin-runtime-v1/runtime/bin/crosvm`입니다.
   shim은 이 바이너리에 들어 있습니다. 상위 어댑터, `fallback/`, `gb-crosvm-real`과 구분하세요.
   [메모리 정책](../patches/tb710fu/terminal/memory-policy.md)을 반영한 어댑터도 함께 빌드해야 합니다.
2. **렌더러를 바꾸면 두 사본을 맞춥니다.** `/system_ext/gb-virt-bin-runtime-v1/runtime/lib64/`와
   `/system_ext/lib64/gb-runtime-v1/`에 동일한 `libvirglrenderer.so`가 필요합니다.
   [마운트 검증 코드](../crates/gb-boot-logger/examples/terminal_mount_worker.rs)의 순서와 형식으로
   주 번들과 private 라이브러리의 `bundle.sha256`을 다시 만들고 `RUNTIME_INVENTORY`와
   `RUNTIME_INVENTORY_BYTES`를 갱신해 검증 프로그램을 재빌드합니다.
   [게스트 Wayland 패치](../patches/tb710fu/mesa/guest-wayland-explicit-feedback.json)의
   `host_renderer_sha256`은 현재 `156a258f…`로 고정돼 있어 R2 이미지의 `72956f78…` 및
   새 파일의 `afd875df…`와 다릅니다. 실제 조합을 재검증한 뒤 그 결과로 고정값을 갱신하세요.
3. **VMM·shim·어댑터를 먼저 검증합니다.** R2 커널에서 2048 MiB로 부팅되는지 확인한 다음
   벤더 모듈과 일치하는 새 커널을 배포합니다. 동시에 배포할 수도 있습니다.
   기존 옵션이 없는 부트 이미지에서 `cmdline_append`에 `gb_vm_pool_mib = "4096"`을 추가하고
   재패킹·서명합니다. 문제가 생기면 이전 커널을 먼저 복원합니다.
4. **4 GiB 조건을 확인합니다.** `crosvm_debian`의 정확한 `--mem=4096` 요청에만 적용됩니다.
   `MemTotal`이 10 GiB 이상이고 유효한 4096 MiB 풀에 2 MiB 페이지가 2045개 이상 남아야 합니다.
   커널의 `gb-ram-pool-v1: ready target=2048 avail=2048`, 어댑터의 `reason=host_and_pool_qualified`,
   게스트의 `free -m`과 실제 메모리 쓰기를 확인합니다. 높은 PCI 주소 배치, 약 8 GiB의
   `RLIMIT_MEMLOCK`, 180초 안의 펌웨어 수락, 재시작과 Android 메모리 압력, 8 GB 기기의
   2048 MiB 복귀도 시험합니다.
5. **그래픽 검증은 분리합니다.** [그래픽 시험 절차](vm-graphics-fixes.md)에 따라 private Venus에서
   어댑터가 설정하는 `GB_ANDROID_IMAGE_BRIDGE_V1=diagnostic-linear-v1`을 확인합니다.
   처음에는 `GB_ANDROID_IMAGE_LINEAR_PROOF_V1`을 끄고 게스트의 explicit feedback부터 검증합니다.
   이후 크기 변경, 가져오기 거절, 창 닫기, 절전 복귀에서 픽셀과 fd 회수를 확인합니다.
   그래픽 회귀 시 백업해 둔 렌더러 두 사본과 일치하는 번들 및 검증 프로그램을 함께 복원합니다.

이번 작업에서 번들 교체, 부트 이미지 제작, 기기 실행은 하지 않았습니다. `terminal-4g-source.json`의
채택 상태와 실기기 검증 플래그도 그대로 유지했습니다.
