# TB710FU Alpha 1 R2 커스텀 이미지 재패킹

[pack-custom-r2.sh](../scripts/pack-custom-r2.sh)는 검증한 R2 원본에서 슬롯 A용 **서명 템플릿 9개**와
[포크 업데이트](fork-update-channel.md) 메타데이터를 만듭니다. 기기에 연결하거나 플래시·초기화·재부팅을 실행하지 않습니다.
각 단계에서 부팅과 회귀 검사를 통과한 뒤에만 다음 변경을 시도하세요.

## Phase 1 · 원본 R2 기준선

1. [Alpha 1 설치 안내](../releases/alpha1/INSTALL.md)에서 지원 기종, ROW 순정 빌드, 슬롯, 백업 및 복구 조건을 확인하세요.
   원본 R2의 첫 부팅, 재부팅, 잠금 해제, Wi-Fi, Bluetooth, 화면, 입력 장치, Terminal 2048 MiB 동작을 기록하세요.
   원본 릴리스와 해당 기기에서 읽어 둔 백업은 별도 보관합니다.
2. **현재 설치기와 원본 R2의 호환성에 주의하세요.** 아래 표의 `NONE` 6개는 상위 디스크립터로 인증됩니다.
   [설치기](../crates/gb-installer/src/avb.rs)는 대상 9개 모두에서 RSA 서명을 요구하므로
   이 원본을 대상으로 `prepare`를 실행하면 거부됩니다. [R2 호환성 안내](fork-update-channel.md#1-릴리스-검사-및-변경점-확인)를 확인하고
   이 경우 첫 설치를 중단하세요. 검사 비활성화나 템플릿 직접 쓰기는 금지합니다. 이전 버전 비교와 재패킹 입력으로는 사용할 수 있습니다.
3. 아래 명령은 저장소 루트에서 실행합니다. `--plan`과 `--dry-run`은 동일합니다.
   고정한 `SHA256SUMS`, 목록에 있는 모든 파일, 압축 전후 해시, 이미지 크기, 파일시스템 헤더,
   AVB 서명·푸터·디스크립터·체인과 선택한 입력을 검사합니다. Docker, 기기, 이미지 추출 파일이 필요 없습니다.
   키를 직접 지정하면 이때도 대조합니다. 최종 EROFS 크기와 실제 패치 적용은 빌드에서 검사합니다.

```sh
export GB_HOST_DIR="$HOME/Workspace/personal/tb710fu-assets"
base="$GB_HOST_DIR/releases/alpha1-r2-device"
out="$GB_HOST_DIR/releases"
pack=./scripts/pack-custom-r2.sh
"$pack" --base-release "$base" --plan
```

### 실제 R2 이미지 구조

크기는 모두 바이트입니다. 파티션은 gzip을 푼 전체 크기이며, 데이터는 푸터가 가리키는 원래 이미지 크기입니다.
마지막 열은 `AVB0` 시작 오프셋입니다.

| 파티션 | 전체 크기 | 형식 | 원본 AVB 서명 | 보호 방식 | 데이터 | 해시 트리 | AVB0 |
| --- | ---: | --- | --- | --- | ---: | ---: | ---: |
| `vbmeta` | 65,536 | AVB0 | SHA256_RSA4096 | 독립 | — | — | 0 |
| `vbmeta_system` | 65,536 | AVB0 | SHA256_RSA2048 | 독립 | — | — | 0 |
| `boot` | 100,663,296 | Android v4 | SHA256_RSA4096 | hash | 35,434,496 | — | 35,434,496 |
| `init_boot` | 8,388,608 | Android v4 | NONE | hash | 2,424,832 | — | 2,424,832 |
| `vendor_boot` | 100,663,296 | Android vendor v4 | NONE | hash | 11,939,840 | — | 11,939,840 |
| `vendor` | 1,885,253,632 | ext4 | NONE | hashtree | 1,855,418,368 | 14,614,528 | 1,870,032,896 |
| `system` | 7,731,982,336 | EROFS | NONE | hashtree | 1,112,113,152 | 8,765,440 | 1,120,878,592 |
| `product` | 3,248,455,680 | EROFS | NONE | hashtree | 1,923,616,768 | 15,155,200 | 1,938,771,968 |
| `system_ext` | 645,853,184 | EROFS | NONE | hashtree | 391,720,960 | 3,092,480 | 394,813,440 |

- 원본 ID는 `googlebookos-tb710fu-alpha1-r2-device-20261021`이며 `SHA256SUMS`의 SHA-256은
  `f2e5e58fe36f4c18167ce6fabc33a729d93251bfae6b35444f4477f7998d7c04`입니다.
  원본 폴더에 복사본이나 다른 파일을 추가해도 검사가 실패합니다.
- `vbmeta`가 `init_boot`, `vendor_boot`, `vendor`를 인증하고 `vbmeta_system`이 `system`, `product`, `system_ext`를 인증합니다.
  롤백 위치는 루트 0, 유지하는 `recovery` 1, `vbmeta_system` 2, `boot` 3입니다. 템플릿 헤더의 인덱스·위치·플래그는 모두 0입니다.
- `vendor`는 ext4의 `extent`와 `shared_blocks`를 사용합니다. 파일시스템 데이터는 그대로 보존합니다.
- 출력에서는 푸터 7개를 원본의 salt와 SHA-256으로 다시 만들고, 상위 이미지 두 개의 디스크립터를 갱신합니다.
  해시 트리는 4 KiB 블록이며 FEC는 없습니다. `vbmeta_system`과 그 하위 3개는 RSA2048, 나머지 5개는 RSA4096으로 서명합니다.
  `prepare`가 **해당 기기**에서 읽은 롤백 인덱스를 `vbmeta`, `vbmeta_system`, `boot`에 각각 반영합니다.
  R2에서 처음 이동할 때 서명과 디스크립터가 바뀌면서 파일시스템을 수정하지 않은 파티션도 원시 해시가 달라질 수 있습니다.
  `plan`의 변경 수와 관계없이 설치기는 9개 범위를 한 세트로 준비합니다.

## 빌드 환경과 경로

- Bash, Python 3.9 이상, Git, OpenSSL, Cargo와 저장소의 고정 버전 `avbtool.py`를 사용합니다.
  Docker에서 Linux ARM64 컨테이너를 실행할 수 있어야 합니다. 도구 이미지와 Cargo 의존성을 처음 받을 때 네트워크가 필요합니다.
  호스트 공유 경로, root 마운트, 루프 장치는 필요 없습니다. tar와 표준 입출력으로 데이터를 옮기며 서명 키는 호스트에서만 사용합니다.
- 기본 키는 `$base/../../keys/testkey_rsa4096.pem`과 `testkey_rsa2048.pem`입니다.
  위치가 다르면 `--root-key FILE --system-key FILE`을 지정하세요. R2 공개 키와 일치하는 AOSP 개발 키만 허용합니다.
- `--out`은 원본 밖의 **존재하지 않는 경로**여야 합니다. 같은 파일시스템의 임시 폴더에서 작업하고 검사가 끝나면 한 번에 공개합니다.
  작업 중 생긴 동명 폴더도 덮어쓰지 않습니다. 파티션 9개의 논리 크기 합계는 약 12.8 GiB입니다.
  호스트에는 여기에 압축본과 빌드 파일, Docker에는 가장 큰 대상 EROFS를 담을 여유 공간이 필요합니다.
  실패하면 오류를 해결하고 새 출력 경로에서 다시 시작하세요.
- 매번 `--base-release`에는 **변경하지 않은 R2**를 사용합니다. 앞 단계의 변경을 유지하려면 그 옵션도 다시 지정하세요.
  기본 포트 버전은 주변기기 또는 Bluetooth 2, 렌더러 3, 4 GiB 4이며 `--min-version` 기본값은 1입니다.
  아래 예시는 순차 검증을 위해 최소 버전을 각각 1, 2, 3으로 제한합니다. 별도 조합이나 후속 배포에는 사용한 적 없는 더 큰 버전을 부여합니다.

## Phase 2a · 키보드·펜과 Bluetooth

```sh
a="$out/tb710fu-r2-v2"
"$pack" --base-release "$base" --with-peripherals --with-bluetooth --plan
"$pack" --base-release "$base" --with-peripherals --with-bluetooth \
  --version 2 --min-version 1 --out "$a"
```

- `--with-peripherals`는 R2의 `Generic.kl`로 [렌더러](../patches/tb710fu/peripherals/render.py)를 실행합니다.
  `17ef:6271` 키보드 KL과 공유 IDC, `17ef:61a1` BLE 펜 버튼 KL만 추가합니다. 펜의 버튼 노드를 터치스크린으로 지정하지 않습니다.
- `--with-bluetooth`는 `/product/etc/build.prop`에 `a2dp`, `le-profiles`, `le-offload`를 차례로 적용합니다.
  AAC·aptX·aptX HD·LDAC 및 LE Audio에 적용된 강제 제한 일부를 해제합니다. 실제 코덱 선택과 오프로드는 기기, 이어폰, 기존 설정에 따라 달라집니다.
  스캔·절전 실험, 보류한 ROW 파일, 서비스 정책은 제외합니다. 두 옵션은 독립적으로 쓸 수 있습니다.
- [주변기기 검증 안내](../patches/tb710fu/peripherals/README.md)에 따라 키보드 재연결, 터치패드, 펜 입력과 버튼을 구분해 확인하세요.
  SBC 재생과 통화가 유지되는지 먼저 검사하고 이어폰별 코덱 협상, LE Audio 연결·재연결 결과를 기록하세요.

## Phase 2b · 호스트 렌더러

[네이티브 빌드 안내](native-cross-builds.md)에 따라 NDK r27b와 렌더러 소스를 준비하세요.
아래는 macOS 예시입니다. Linux에서는 SDK 위치와 호스트 툴체인 디렉터리를 `linux-x86_64`에 맞춥니다.
Linux ARM64 호스트에서는 NDK의 x86-64 도구를 실행할 수 있는 환경이 추가로 필요합니다.
네이티브 파일을 교체할 때마다 Rust 1.100.1과 Android 타깃으로 번들 검사 프로그램도 다시 빌드합니다.
R2의 `gb-terminal-mount`와 상위 어댑터는 동적 로더를 사용하지 않는 AArch64 실행 파일입니다.
검사 프로그램과 아래 어댑터 빌드는 이 형식을 유지하고 로드 세그먼트를 64 KiB로 정렬합니다.

```sh
export ANDROID_SDK_ROOT="$HOME/Library/Android/sdk"
export ANDROID_NDK_HOME="$ANDROID_SDK_ROOT/ndk/27.1.12297006"
rustup toolchain install 1.100.1 --profile minimal --target aarch64-linux-android
build=$(mktemp -d)
./scripts/build-virglrenderer-android.sh --build --out "$build/renderer"
lib="$build/renderer/libvirglrenderer.so"
b="$out/tb710fu-r2-v3"
"$pack" --base-release "$base" --with-peripherals --with-bluetooth \
  --with-virglrenderer "$lib" --version 3 --min-version 2 --out "$b"
```

ELF64 AArch64, 16 KiB 정렬, SONAME, 동적 의존성 4개, R2 VMM이 요구하는 심벌 33개를 확인합니다.
`/system_ext/gb-virt-bin-runtime-v1/runtime/lib64/`와 `/system_ext/lib64/gb-runtime-v1/`의 두 사본을
같은 파일로 교체합니다. 양쪽 `bundle.sha256`을 갱신하고 임시 소스 복사본에서 새 번들 해시와 길이를 반영한
`/system_ext/bin/gb-terminal-mount`를 빌드합니다. 실제 로딩, Terminal 시작·종료·재시작, GPU 렌더링, 절전 복귀를
확인하세요. 게스트 Wayland 패치와의 조합은 [네이티브 빌드 안내](native-cross-builds.md#패키징과-실기기-확인-순서)에 따라 별도 검증합니다.

## Phase 2c · 4 GiB VM 묶음

**커널만 교체하지 마세요.** 4096 MiB 풀이 활성화된 상태에서 R2 VMM은 2048 MiB 요청도 거부할 수 있습니다.
[메모리 정책](../patches/tb710fu/terminal/memory-policy.md)에 따라 새 커널 `Image`, 4 GiB shim을 내장한
`crosvm`, 호스트와 풀 상태를 검사하는 어댑터를 **한 릴리스에 함께** 넣습니다. 하나라도 빠지면 빌드하지 않습니다.

아래는 개발용 오프라인 패키지 생성 예시입니다. [커널 스크립트](dev-workflow-macos.md#4-terminal-4-gib-커널-검증과-개발용-image)의
`Image`는 `gki_defconfig`와 Clang 16으로 빌드합니다. **이 개발용 커널을 기기에 쓰지 마세요.**
배포 후보는 R2의 기기 설정·커널 릴리스·벤더 모듈·서명 호환성과 Android 툴체인을 별도로 검증해야 합니다.

```sh
./scripts/build-crosvm-4g.sh --build --release-dir "$base" \
  --renderer "$lib" --out "$build/vmm"
./scripts/build-kernel-4g.sh --build-image \
  --kernel-source "$base/kernel-source.tar.gz" --out "$build/kernel"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android35-clang"
export CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS='-C target-feature=+crt-static -C link-arg=-Wl,-z,max-page-size=65536 -C strip=symbols -C link-arg=-Wl,--build-id=sha1'
cargo +1.100.1 build --locked --release --target-dir "$build/adapter" \
  --target aarch64-linux-android -p gb-boot-logger --example crosvm_runtime_adapter
adapter="$build/adapter/aarch64-linux-android/release/examples/crosvm_runtime_adapter"
c="$out/tb710fu-r2-v4"
"$pack" --base-release "$base" --with-peripherals --with-bluetooth \
  --with-virglrenderer "$lib" \
  --with-4g-vm "$build/kernel/Image" "$build/vmm/crosvm" "$adapter" \
  --version 4 --min-version 3 --out "$c"
```

- ARM64 헤더와 커널 패치 표식, VMM의 ELF·R2 심벌·내장 shim 해시, 어댑터의 정책 표식을 검사합니다.
  [검증한 shim](native-cross-builds.md#이번-실행에서-확인한-결과)과 다른 빌드는 다시 검토해야 합니다.
  이 검사는 실행 시 동작이나 벤더 ABI를 증명하지 않습니다.
- 개발용 커널을 전체 링크한 시험에서 `Image`는 35,887,616바이트였고 SHA-256은
  `d6ae53252c73c5b4e1da09205dcb868a9399c5515e2bf92c1b8a89fbe93119f7`이었습니다.
  `DW_TAG_label` 처리 경고가 267건 발생했습니다. 빌드 도구와 설정에 따라 달라질 수 있는 참고값입니다.
- 런타임의 `runtime/bin/crosvm`과 상위 `crosvm` 어댑터를 구분하며 `fallback/`은 유지합니다.
  R2의 커널 전용 boot v4에서 기존 `gb_vm_pool_mib=2048` 한 개를 `gb_vm_pool_mib=4096`으로 교체합니다.
- 기기 검증은 `MemTotal` 10 GiB 이상, 커널 보고값 4096 MiB, 사용 가능한 2 MiB 페이지 2045개 이상을
  모두 만족할 때만 `reason=host_and_pool_qualified`와 게스트의 실제 메모리를 확인합니다. 나머지 경우에는
  2048 MiB로 돌아가는지 확인하세요. 부팅 직후의 풀 로그, 게스트 주소 배치, 반복 시작·종료 후 누수도 점검합니다.

## 출력 검증과 기기별 준비

빌드에서 원본 파티션 크기와 AVB 예약 공간을 둘 다 검사합니다. EROFS는 `erofs-utils 1.8.6`의 **실험적**
`--incremental=data` 모드를 사용합니다. 원본 inode의 UID·GID·모드·링크 수·시각·SELinux 및 capability를 대조하고
`fsck.erofs`와 전체 파일·심볼릭 링크의 내용 검사를 통과해야 합니다. 변경하지 않은 데이터의 디스크립터와
유지 파티션의 체인도 대조합니다. 최종 gzip은 시각·파일명 필드를 고정하며 도구 버전이 바뀌면 해시를 다시 확인하세요.

완성된 디렉터리에는 `*.img.gz` 9개와 `manifest.json`, `IMAGES_SHA256SUMS`, `SHA256SUMS`,
`fork-update.json`이 있습니다. `IMAGES_SHA256SUMS`는 압축 전 이미지용입니다. `SHA256SUMS`가 압축본과 두 메타데이터 파일을,
`fork-update.json`이 그 목록과 원시 이미지 해시를 고정합니다. 빌드가 출력한 마지막 SHA-256을 별도로 보관하세요.
배포본을 받을 때는 신뢰하는 별도 경로로 확인한 값을 사용합니다.

```sh
# PIN_A, PIN_B, PIN_C는 각 빌드의 fork-update.json에 대해 별도 보관한 SHA-256입니다.
./scripts/update-fork.sh check "$a" --sha256 "$PIN_A"
./scripts/update-fork.sh plan "$base" "$a" --sha256 "$PIN_A"
./scripts/update-fork.sh check "$b" --sha256 "$PIN_B"
./scripts/update-fork.sh plan "$a" "$b" --current-sha256 "$PIN_A" --sha256 "$PIN_B"
./scripts/update-fork.sh check "$c" --sha256 "$PIN_C"
./scripts/update-fork.sh plan "$b" "$c" --current-sha256 "$PIN_B" --sha256 "$PIN_C"
```

[기기별 준비 및 검토](fork-update-channel.md#2-기기별-준비-및-검토)에서 실제 설치한 현재 릴리스, 대상 릴리스,
신뢰한 해시, 해당 태블릿의 UFS 일련번호와 새 작업 경로를 사용하세요. `prepare`가 만든 계획에서 9개 범위와 기기별 롤백 값을
확인하기 전에는 쓰기 단계로 넘어가지 마세요. `check`나 `prepare` 성공만으로 부팅이나 데이터 보존을 보장할 수 없습니다.
패키지에는 재배포 허가를 확인하지 않은 Google·Lenovo 펌웨어가 포함되므로 공개 배포하지 마세요.

## 패키저 자체 검사

저장소 루트에서 다음 명령을 실행합니다. 단위 테스트는 임시 RSA 키와 작은 합성 이미지로
서명·크기·체인·오버레이 검사와 실패 경로를 확인합니다. 실제 R2와 Docker 없이 실행할 수 있습니다.
실제 릴리스의 검사는 위의 `--plan`, 빌드, `update-fork.sh check`를 각각 실행하세요.

```sh
bash -n scripts/pack-custom-r2.sh
shellcheck scripts/pack-custom-r2.sh
python3 -m unittest tests/test_pack_custom_r2.py
```

### 실제 R2로 확인한 범위

- 위 조합으로 만든 2a·2b·2c 모두 `check`에서 압축본과 원시 이미지 9쌍을 통과했습니다.
  `plan`의 변경 수는 R2 → 2a가 9개, 2a → 2b가 2개(`system_ext`, `vbmeta_system`),
  2b → 2c가 3개(앞의 두 개와 `boot`)였습니다. 첫 단계에서도 패치하지 않은
  `boot`, `init_boot`, `vendor_boot`, `vendor`, `system_ext`의 데이터 영역은 원본과 바이트 단위로 같았습니다.
- 2b와 2c의 `system_ext`를 다른 임시 경로에서 각각 다시 빌드했습니다.
  두 경우 모두 번들 검사 프로그램, 서명한 이미지, gzip 파일의 SHA-256이 첫 빌드와 일치했습니다.
- 세 패키지 모두 모의 UFS·GPT·논리 파티션과 서명한 시험용 읽기 결과로 `gb_installer::prepare`를 실행했습니다.
  매번 9개 쓰기 범위와 최종 AVB 서명을 확인했고 세 템플릿에만 각자의 시험용 롤백 값이 반영됐습니다.
  태블릿 연결·플래시·부팅·실제 롤백 한계와 주변기기 동작은 이 시험에 포함되지 않습니다.
