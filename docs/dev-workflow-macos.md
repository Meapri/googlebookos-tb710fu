# macOS 개발 가이드

Apple Silicon Mac에서 이 포크를 고치고, 검사하고, 푸시하는 방법입니다.
1~4장은 태블릿 없이 할 수 있습니다. 기기가 도착하면 5장의 순정 기준선부터 기록하세요.

## 1. 기기 도착 전 개발 순서

체크아웃 루트에서 실행합니다. 새 터미널을 열 때도 두 경로를 설정하세요.

```sh
export GB_HOST_DIR="$HOME/Workspace/personal/tb710fu-assets"
export RELEASE="$GB_HOST_DIR/releases/alpha1-r2-device"
./scripts/setup-macos-host.sh --check
# 빠진 도구가 있을 때만 ./scripts/setup-macos-host.sh --setup
(cd "$RELEASE" && shasum -a 256 -c SHA256SUMS)
./scripts/check.sh
./scripts/check.sh --docker
./scripts/build-kernel-4g.sh --verify-patches
./scripts/build-kernel-4g.sh --compile-check
```

릴리스 파일을 모두 받은 뒤 해시가 전부 `OK`인지 확인합니다. 변경할 때마다 관련 테스트와
macOS 검사를 돌리고, 푸시 전에 Linux 전체 검사를 돌립니다. 커널 패치를 바꾼 경우
4장의 입력·출력 해시와 컴파일까지 다시 확인합니다. 빌드 성공만으로 12 GB 기기나
Terminal 4 GiB가 검증되지는 않습니다.

## 2. 호스트 준비

`setup-macos-host.sh`는 다음 항목을 확인하고, 빠진 것마다 실행할 명령을 알려 줍니다.
필수 항목이 하나라도 빠지면 종료 코드가 1입니다.

- Xcode Command Line Tools, Homebrew
- Rust: `Cargo.toml`의 `rust-version` 이상, `rustfmt`와 `clippy` 포함
- Python 3.10 이상, OpenSSL, `libusb`, `7zz`, `adb`
- EDL 클라이언트: 설치기가 요구하는 커밋이고 수정된 파일이 없는지
- EDL용 Python 환경: PyUSB가 `libusb`를 실제로 불러오는지
- AOSP AVB 테스트 키: SHA-256이 AOSP 원본과 같은지

Docker는 선택 항목이라 없어도 통과합니다.

`--setup`은 빠진 것만 설치하므로 여러 번 실행해도 됩니다. Rust와 Homebrew는 직접
설치해야 합니다. 이미 있는 파일이 기대와 다르면(다른 커밋, 다른 키) 덮어쓰지 않고
알려 주기만 합니다.

### 영구 보관 폴더

이 Mac에서는 `/Users/naen/Workspace/personal/tb710fu-assets/`를 씁니다. 체크아웃을
교체해도 유지되도록 펌웨어, 키, 기기별 자료는 저장소 밖에 둡니다.

```text
tb710fu-assets/
  edl-host/                     고정 커밋의 bkerler/edl
  edl-python/                   EDL용 Python 가상 환경
  keys/                         testkey_rsa4096.pem, testkey_rsa2048.pem
  releases/alpha1-r2-device/    SHA256SUMS, manifest.json, *.img.gz, kernel-source.tar.gz 등
  stock/                        TB710FU_ROW_*.7z, 추출한 xbl_s_devprg_ns.melf
  builds/                       선택한 커널 빌드 결과
  captures/                     기기별 순정 기준선과 설치 후 비교 자료
  install-work/                 기기별 설치 준비 결과
```

`setup-macos-host.sh --setup`은 앞의 세 폴더를 준비합니다. 릴리스와 순정 펌웨어는 별도로
받아야 합니다. 마지막 세 출력 폴더는 필요할 때 만듭니다. 기기별 자료는 비공개로 보관하세요.
`GB_HOST_DIR`을 생략하면 호스트 준비 스크립트와 `check.sh`는 체크아웃의 상위 폴더를
찾습니다. 준비 스크립트만 경로를 바꾸려면 `--dir DIR`을 씁니다.

macOS의 `python3`가 3.10 미만일 수 있으므로 설치기에는 항상
`--python "$GB_HOST_DIR/edl-python/bin/python"`을 지정하세요.

호스트 준비 스크립트는 순정 프로그래머를 검사하지 않습니다. 해당 ROW 펌웨어에서 추출한 뒤
[설치 안내](../releases/alpha1/INSTALL.md)의 SHA-256과 일치하는지 별도로 확인하세요.

```sh
printf '%s  %s\n' '87f8f12681b556258a5c30df95595d4b9fa624e34f0181f25840fdb80b208dc5' \
  "$GB_HOST_DIR/stock/xbl_s_devprg_ns.melf" | shasum -a 256 -c -
```

## 3. 검사

### macOS에서 바로

```sh
./scripts/check.sh
```

macOS에서는 중간에 실패해도 끝까지 진행한 뒤, 실패한 단계를 모아서 보여 줍니다.

| 단계 | 내용 |
| --- | --- |
| 포맷 | `cargo fmt --check` |
| Clippy | Linux 전용 코드를 뺀 모든 크레이트 |
| 테스트 | Linux 전용 테스트를 뺀 모든 크레이트 |
| 설치기 | 서명된 이미지와 가짜 EDL 장치를 쓰는 테스트까지 포함 |
| EDL 브리지 | Python 테스트, USB에 접근하지 않음 |
| 그래픽 | `tests/virglrenderer_drafts/run_tests.py`가 있으면 실행 |
| Phone Link | JDK가 있으면 `crates/gb-framework/src/phone_link_ui_probe/host_tests.py` 실행 |
| 셸 스크립트 | `scripts/`의 확장자 없는 실행 셸 파일과 `scripts/`, `crates/`, `patches/`의 모든 `*.sh`에 `bash -n` 적용 |
| 릴리스 빌드 | `gb`, `gb-install` |

그래픽, Phone Link, 셸 문법 검사는 Linux에서도 실행합니다. Python 실행 파일은
`GB_PYTHON`으로 고를 수 있습니다. Docker에서는 컨테이너 안의 Python과 JDK를 씁니다.
테스트 파일이 없거나 Phone Link에 필요한 `javac`와 `java`가 동작하지 않으면
`SKIP` 사유가 표시됩니다. 실행된 테스트가 실패하면 검사도 실패합니다. 기본 Rust 이미지에
JDK가 없으면 Mac에서 JDK를 설치하고 `./scripts/check.sh`로 확인하거나, JDK를 포함한
Rust 이미지 이름을 `GB_CHECK_DOCKER_IMAGE`로 지정하세요.

macOS에서 검사하지 못한 항목은 마지막에 목록으로 나옵니다.

- **`gb-boot-logger` 크레이트와 일부 예제**: Linux 전용 시스템 콜을 써서 macOS에서
  컴파일되지 않습니다.
- **결과 폴더를 만드는 일부 테스트**: `gb_core::publish_directory`가 Linux의
  `renameat2`만 지원해서 macOS에서는 실패합니다. 같은 이유로 `gb`에서 결과를 폴더로
  내보내는 명령도 macOS에서 실패하므로, 그런 작업은 Linux에서 실행하세요.

macOS 구현이 추가되어 이 테스트들이 통과하면 `check.sh`가 목록에서 빼라고 알려 줍니다.

작업 중에는 고친 크레이트만 검사하는 편이 빠릅니다.

```sh
cargo test --locked -p gb-installer -- --include-ignored --test-threads=1
cargo clippy --locked -p gb-avb --all-targets -- -D warnings
```

### Linux 전체 검사

```sh
brew install colima docker              # 처음 한 번
colima start --cpu 6 --memory 6         # Mac을 다시 켰을 때도 필요
./scripts/check.sh --docker
```

Rust 컨테이너 안에서 Linux용 `check.sh`를 그대로 실행합니다. `gb-boot-logger`나
Linux 전용 코드를 고쳤다면 푸시하기 전에 꼭 실행하세요.

- 커밋하지 않은 변경과 새 파일도 포함합니다. `.gitignore`에 걸리는 파일은 뺍니다.
- 소스를 컨테이너로 직접 보내므로 Colima에 이 폴더를 마운트하지 않아도 됩니다.
- Apple Silicon에서는 arm64 Linux로 검사합니다. x86_64는 CI가 검사합니다.
- 메모리가 부족하면 `CARGO_BUILD_JOBS=3 ./scripts/check.sh --docker`로 병렬 작업을 줄이세요.

빌드 캐시는 Docker 볼륨에 남고 6GB쯤 차지합니다. 지우려면 다음을 실행하세요.

```sh
docker volume rm googlebookos-check-registry googlebookos-check-target
```

## 4. Terminal 4 GiB 커널 검증과 개발용 Image

> **빌드 결과를 플래시하지 마세요.** 기존 R2 crosvm은 4096 MiB 풀 보고를 거부해
> 2 GiB Terminal도 시작하지 못할 수 있습니다. [메모리 정책](../patches/tb710fu/terminal/memory-policy.md)에
> 따라 crosvm과 shim을 같은 소스에서 다시 빌드하고 런타임 어댑터와 함께 커널보다
> 먼저 또는 동시에 배포해야 합니다. R2에서 사용하는 Terminal 메모리는 2048 MiB입니다.

[빌드 스크립트](../scripts/build-kernel-4g.sh)는 Alpha 1 R2에 포함된 커널 소스를 사용합니다.
`--kernel-source`의 기본값은 `$GB_HOST_DIR/releases/alpha1-r2-device/kernel-source.tar.gz`입니다.
이 스크립트는 `GB_HOST_DIR`을 지정하지 않아도 2장의 영구 보관 폴더를 찾습니다.

<!-- kernel-compile-check -->
```sh
# 1. Mac의 임시 폴더에서 패치 대상 파일 4개만 검증
./scripts/build-kernel-4g.sh --verify-patches --kernel-source "$RELEASE/kernel-source.tar.gz"

# 2. ARM64 Linux에서 Gunyah 드라이버를 컴파일하고 오브젝트와 설정을 보관
run="$GB_HOST_DIR/builds/$(date -u +%Y%m%dT%H%M%SZ)"
./scripts/build-kernel-4g.sh --compile-check --out "$run/objects"
(cd "$run/objects" && shasum -a 256 -c SHA256SUMS)

# 3. 필요할 때만 전체 커널을 링크해 개발용 Image 생성
GB_KERNEL_JOBS=4 ./scripts/build-kernel-4g.sh --build-image --out "$run/image"
(cd "$run/image" && shasum -a 256 -c SHA256SUMS)
```

- 세 모드 모두 R2 압축 파일의 SHA-256과 [패치 명세](../patches/tb710fu/terminal/terminal-4g-source.json)의
  해시를 확인합니다. `gunyah-terminal-4g.patch`를 적용하고 되돌리면서 각 파일의 변경 전,
  변경 후, 복구 후 해시를 비교합니다. 원본 압축 파일은 수정하지 않습니다.
- `--verify-patches`는 Python 3, Git, tar만 사용합니다. `--out`을 주면
  `verification.txt`에 결과를 남깁니다.
- 두 빌드 모드는 소스 압축 파일과 패치, 명세만 tar로 전송합니다. Colima 공유 폴더가
  필요 없습니다. 대소문자를 구분하는 일회용 Linux 컨테이너 안에서 소스를 풀고 패치를
  다시 적용합니다. 첫 실행에는 Docker 이미지와 빌드 도구를 받기 위한 네트워크가 필요합니다.
- ARM64 `gki_defconfig`와 소스에 포함된 공개 인증서를 사용합니다. `gb-runtime-share.o`와
  `gb-ram-pool.o`의 아키텍처 및 `gb_gunyah_pool_info` 참조와 정의를 검사합니다.
  `--build-image`는 `make Image` 후 링크된 심벌과 ARM64 이미지 헤더도 확인합니다.
- 빌드 시각, 빌드 번호, 사용자와 호스트 이름은 고정합니다. `build-info.txt`에 소스와
  패치 해시, 커널 릴리스, 실제 설치된 빌드 도구 버전을 남깁니다. Docker 기본 이미지의
  다이제스트는 고정돼 있지만 새로 설치한 Debian 패키지의 버전은 달라질 수 있습니다.
- `--out`에는 새 폴더나 빈 폴더를 지정하세요. 빌드 결과에는 오브젝트 두 개, `.config`,
  `build-info.txt`, `SHA256SUMS`가 들어갑니다. 전체 빌드에는 `Image`도 포함됩니다.
  출력 경로를 생략하면 컴파일 검사 결과는 폐기하고 전체 빌드는 `./artifacts/kernel-4g/`에
  저장합니다. 빌드 중 `--out -`를 쓰면 표준 출력으로 tar 파일을 보냅니다.

여기서는 Debian Clang/LLD 16을 사용합니다. 이 설정의 커널 릴리스 문자열은
`6.1.128`이고 R2의 `manifest.json`에는 `6.1.128-android14-11-g5c2cea985a84-ab13606743`으로
기록돼 있습니다. 배포용 Android Clang 17 `r487747c`, 실기기 설정, 벤더 모듈 및
서명 호환성은 [커널 패치 안내](../patches/tb710fu/kernel/README.md)에 따라 별도로
확인하세요. 이 스크립트는 `boot.img` 재조립, 커널 명령줄 변경, AVB 서명,
기기 쓰기를 수행하지 않습니다.

## 5. 기기 도착 후 검증 순서

### 순정 ZUI에서 먼저 기록하기

태블릿에 키보드, 터치패드, 펜, 블루투스 오디오, USB-C 화면을 연결합니다. 화면이
USB-C 포트를 쓰면 무선 ADB를 사용하세요. `ADB_SERIAL`은 `adb devices`에 나온 값으로 바꿉니다.

```sh
adb devices
baseline="$GB_HOST_DIR/captures/stock-$(date -u +%Y%m%dT%H%M%SZ)"
./scripts/capture-stock-baseline.sh -s ADB_SERIAL --out "$baseline"
cat "$baseline/summary.txt"
```

모델 TB710FU, 순정 `ZUI_17.5.04.059_260327_ROW`, 활성 슬롯 `_a`, 실제 메모리와
주변기기를 확인합니다. 종료 코드 2는 누락 항목이 있다는 뜻입니다. 설치 전 원인을
확인하고 기준선을 따로 백업하세요. 이 기록으로는 파티션을 복원할 수 없습니다.

### EDL 읽기와 설치 계획 확인

> **주의:** `flash --execute`는 태블릿에 실제로 씁니다. 먼저 전체 스톡 백업과 검증된
> 복구 방법을 준비하고 [설치 안내](../releases/alpha1/INSTALL.md)를 끝까지 읽으세요.
> 이 안내에 따르면 macOS에서의 USB 설치는 아직 실제 기기로 검증되지 않았습니다.

`scripts/install/install.sh`는 현재 소스로 설치기를 빌드해 실행합니다. 태블릿을 EDL
모드(USB ID `05c6:9008`)로 한 대만 연결하고, LTBox 같은 다른 EDL 프로그램은 닫으세요.
스톡 프로그래머 `xbl_s_devprg_ns.melf`는 사용 중인 펌웨어에서 직접 구해야 합니다.

```sh
loader="$GB_HOST_DIR/stock/xbl_s_devprg_ns.melf"  # 일치하는 순정 펌웨어에서 추출한 실제 경로
work="$GB_HOST_DIR/install-work/$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$GB_HOST_DIR/install-work"
EDL=(--edl-client "$GB_HOST_DIR/edl-host" --python "$GB_HOST_DIR/edl-python/bin/python"
     --loader "$loader")

# 1. UFS 시리얼 확인. ADB 시리얼과 다릅니다.
./scripts/install/install.sh probe "${EDL[@]}"

# 2. 태블릿을 읽어 그 기기 전용 이미지를 준비합니다. 태블릿에는 쓰지 않습니다.
./scripts/install/install.sh prepare "${EDL[@]}" \
  --package "$RELEASE" --work "$work" --serial UFS_SERIAL \
  --root-key "$GB_HOST_DIR/keys/testkey_rsa4096.pem" --system-key "$GB_HOST_DIR/keys/testkey_rsa2048.pem" \
  --avbtool third_party/avb/avbtool.py

# 3. 쓸 내용을 미리 봅니다. USB에 접근하지 않습니다.
./scripts/install/install.sh flash --work "$work" --serial UFS_SERIAL
```

실제 쓰기(`--execute`)와 `reset`은 설치 안내의 3~4장을 따르세요. `libusb`를 자동으로 찾지
못하면 `--libusb /opt/homebrew/lib/libusb-1.0.dylib`를 추가하세요.

작업 폴더(`install-work`)에는 기기 고유 정보가 들어 있으니 공유하거나 커밋하지 마세요.

브리지나 설치기 코드를 고칠 때는 태블릿 없이 다음 테스트로 확인할 수 있습니다.

```sh
cargo test --locked -p gb-installer -- --include-ignored --test-threads=1
"$GB_HOST_DIR/edl-python/bin/python" -m unittest discover -s tests -p test_edl_installer_bridge.py
```

### 설치 후 같은 조건에서 비교하기

별도로 검증한 설치 절차를 마치고 Googlebook OS가 부팅되면 주변기기를 같은 구성으로
연결합니다. ADB를 다시 확인하고 `baseline`에는 저장해 둔 순정 캡처 경로를 사용하세요.

```sh
./scripts/verify-12gb-peripherals.sh -s ADB_SERIAL --diff "$baseline" \
  --out "$GB_HOST_DIR/captures/after-$(date -u +%Y%m%dT%H%M%SZ)"
```

[주변기기 계획](bringup-peripherals-plan.md)에 따라 키 입력, 터치패드, 펜 필압, 소리,
화면 출력, 절전 복귀를 직접 시험합니다. 한 번에 한 가지씩 수정하고 3장의 검사와
동일한 비교를 반복합니다. Terminal 4 GiB는 별도 검증 항목입니다. [메모리 정책](../patches/tb710fu/terminal/memory-policy.md)의
풀 확보량, 어댑터 로그, 게스트 실사용, 재시작, Android 메모리 압박과 8 GB 기기
폴백까지 확인하기 전에는 지원 여부를 확정하지 마세요.

## 6. 푸시와 CI

`origin`은 이 포크, `upstream`은 원본 저장소입니다. `upstream`이 없으면 추가하세요.

```sh
git remote add upstream https://github.com/bangprovn/googlebookos-tb710fu.git
```

작업은 브랜치에서 합니다.

```sh
git switch -c feat/my-change
./scripts/check.sh
git add -p
git commit
git push -u origin HEAD
gh run watch --repo "$(git remote get-url origin)"
```

[CI](../.github/workflows/ci.yml)는 모든 브랜치 푸시와 PR에서 `./scripts/check.sh`를 두 환경에서
실행합니다. `ubuntu-latest`에서는 전체 검사를, `macos-latest`에서는 3장의 macOS 검사를
합니다. 두 작업이 모두 통과하면 병합할 수 있습니다.

`gh pr create`는 포크에서 실행하면 원본 저장소를 대상으로 고를 수 있습니다. 이 포크에
PR을 만들려면 저장소를 직접 지정하세요.

```sh
gh pr create --repo "$(git remote get-url origin)" --base main
```

원본의 변경을 가져올 때는 다음과 같이 합니다.

```sh
git fetch upstream
git switch main
git merge --ff-only upstream/main    # 포크의 main에만 있는 커밋이 있으면 git merge upstream/main
git push origin main
```

펌웨어, 이미지, 키, 프로그래머 파일은 커밋하지 마세요. `.gitignore`가 흔한 확장자를
막지만 `.melf`는 막지 않습니다.

## 7. 문제 해결

| 증상 | 해결 |
| --- | --- |
| 코드를 고치지 않았는데 Clippy가 실패함 | `rust-toolchain.toml`이 `stable`을 쓰므로 새 Rust 버전의 검사 규칙이 원인일 수 있습니다. `rustc --version`이 CI와 같은지 보고, 지적된 코드를 고치세요. |
| `the Docker daemon is not reachable` | `colima start --cpu 6 --memory 6` |
| 컨테이너 빌드가 `signal: 9`로 종료됨 | 메모리 부족입니다. `CARGO_BUILD_JOBS`를 줄이거나 Colima 메모리를 늘리세요. |
| 커널 빌드 중 `die__process_unit: DW_TAG_label` 경고 | Debian `pahole` 1.24가 일부 디버그 레이블을 처리하지 못한 경우입니다. 빌드 종료 코드와 `SHA256SUMS`를 확인하세요. BTF 정보의 정확성은 별도 확인이 필요합니다. |
| 고친 코드와 검사 결과가 맞지 않음 | 여러 체크아웃이 `CARGO_TARGET_DIR` 하나를 같이 쓰면 다른 쪽의 빌드 결과가 재사용될 수 있습니다. 체크아웃마다 따로 두세요. |
| 테스트 중 `another installer owns this work directory` | 설치기 테스트끼리 동시에 실행되면 드물게 생깁니다. `--test-threads=1`을 붙이세요. 실제 설치 중에 나왔다면 다른 설치기가 실행 중인지 확인하세요. |
| `EDL checkout has modifications` | `edl-host`에 바뀐 파일이 있습니다. `git -C ../edl-host status`로 확인하고 정리하세요. |
| `atomic no-replace publication requires a host adapter` | macOS가 지원하지 않는 기능입니다. Linux나 컨테이너에서 실행하세요. |
