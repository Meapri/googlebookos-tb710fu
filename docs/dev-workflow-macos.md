# macOS 개발 가이드

Apple Silicon Mac에서 이 포크를 고치고, 검사하고, 푸시하는 방법입니다.
태블릿이 없어도 5장(EDL)을 뺀 모든 과정을 진행할 수 있습니다.

## 1. 빠른 시작

```sh
./scripts/setup-macos-host.sh            # 준비 상태 확인 (아무것도 바꾸지 않음)
./scripts/setup-macos-host.sh --setup    # 빠진 도구 설치
./scripts/check.sh                       # macOS에서 가능한 검사
./scripts/check.sh --docker              # Linux 전체 검사 (Docker/Colima)
git push -u origin HEAD                  # CI가 Linux와 macOS에서 다시 검사
```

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

EDL 도구와 키는 소스 체크아웃 **바깥**에 둡니다. 기본 위치는 체크아웃과 같은 폴더입니다.

```text
작업 폴더/
  googlebookos-tb710fu/   이 저장소
  edl-host/               bkerler/edl, 고정 커밋
  edl-python/             EDL용 Python 가상 환경
  keys/                   testkey_rsa4096.pem, testkey_rsa2048.pem
```

다른 위치를 쓰려면 `--dir 경로`를 주거나 `GB_HOST_DIR` 환경 변수를 설정하세요.

macOS에 기본으로 들어 있는 `python3`는 3.9라서 EDL 클라이언트를 실행할 수 없습니다.
설치기를 실행할 때는 항상 `--python ../edl-python/bin/python`을 주세요.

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
| 셸 스크립트 | `bash -n` 문법 검사 |
| 릴리스 빌드 | `gb`, `gb-install` |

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

## 4. 커널 패치 컴파일 확인

커널 소스는 Docker 볼륨에 둡니다. macOS 파일 시스템은 기본적으로 대소문자를 구분하지
않아서, 이름의 대소문자만 다른 커널 파일들이 서로 덮어쓰기 때문입니다.

다음은 [커널 패치 문서](../patches/tb710fu/kernel/README.md)의 기준 커밋을 받아 패치
하나를 적용하고 Gunyah 드라이버를 arm64로 컴파일합니다. 볼륨에 약 2GB가 필요하고,
다시 실행하면 받아 둔 소스를 재사용합니다.

<!-- kernel-compile-check -->
```sh
COPYFILE_DISABLE=1 tar --no-xattrs -cf - patches/tb710fu/kernel |
docker run --rm -i --init -v googlebookos-kernel:/kernel debian:bookworm bash -euc '
  tar -xf - --no-same-owner -C /tmp
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    git ca-certificates make clang lld llvm bc bison flex libssl-dev libelf-dev python3 >/dev/null

  git init -q /kernel/common
  cd /kernel/common
  git fetch -q --depth 1 https://android.googlesource.com/kernel/common \
    5c2cea985a841939e6d074cbed2019dec0245fcd
  git checkout -q -f FETCH_HEAD
  git clean -fdq
  git apply /tmp/patches/tb710fu/kernel/gunyah-kvcalloc.patch

  export ARCH=arm64 LLVM=1
  make -s gki_defconfig
  make -s -j"$(nproc)" drivers/virt/gunyah/
  ls -l drivers/virt/gunyah/*.o
'
```

이 결과로 알 수 있는 것은 **패치가 적용되고 컴파일된다**는 것뿐입니다. 여기서 만든
파일을 태블릿에 쓰지 마세요.

- 실제 커널은 Android Clang 17 `r487747c`로 빌드해야 하는데, 위 명령은 Debian의 Clang을
  씁니다. AOSP는 `r487747c`를 `linux-x86`용으로 배포하므로 실제 빌드에는 x86_64 Linux를
  쓰세요.
- 태블릿의 커널 설정, 벤더 모듈, 모듈 서명 인증서와도 맞아야 합니다.
- 패치끼리 순서와 의존 관계가 있어, 기준 커밋에 바로 적용되지 않는 패치도 있습니다.
  `patches/tb710fu/kernel/`의 JSON에 적힌 입력 해시를 먼저 확인하세요.

## 5. EDL 작업

> **주의:** `flash --execute`는 태블릿에 실제로 씁니다. 먼저 전체 스톡 백업과 검증된
> 복구 방법을 준비하고 [설치 안내](../releases/alpha1/INSTALL.md)를 끝까지 읽으세요.
> 이 안내에 따르면 macOS에서의 USB 설치는 아직 실제 기기로 검증되지 않았습니다.

`scripts/install/install.sh`는 현재 소스로 설치기를 빌드해 실행합니다. 태블릿을 EDL
모드(USB ID `05c6:9008`)로 한 대만 연결하고, LTBox 같은 다른 EDL 프로그램은 닫으세요.
스톡 프로그래머 `xbl_s_devprg_ns.melf`는 사용 중인 펌웨어에서 직접 구해야 합니다.

```sh
EDL=(--edl-client ../edl-host --python ../edl-python/bin/python
     --loader /path/to/stock/xbl_s_devprg_ns.melf)

# 1. UFS 시리얼 확인. ADB 시리얼과 다릅니다.
./scripts/install/install.sh probe "${EDL[@]}"

# 2. 태블릿을 읽어 그 기기 전용 이미지를 준비합니다. 태블릿에는 쓰지 않습니다.
./scripts/install/install.sh prepare "${EDL[@]}" \
  --package /path/to/downloaded-release --work ../install-work --serial UFS_SERIAL \
  --root-key ../keys/testkey_rsa4096.pem --system-key ../keys/testkey_rsa2048.pem \
  --avbtool third_party/avb/avbtool.py

# 3. 쓸 내용을 미리 봅니다. USB에 접근하지 않습니다.
./scripts/install/install.sh flash --work ../install-work --serial UFS_SERIAL
```

실제 쓰기(`--execute`)와 `reset`은 설치 안내의 3~4장을 따르세요. `libusb`를 자동으로 찾지
못하면 `--libusb /opt/homebrew/lib/libusb-1.0.dylib`를 추가하세요.

작업 폴더(`install-work`)에는 기기 고유 정보가 들어 있으니 공유하거나 커밋하지 마세요.

브리지나 설치기 코드를 고칠 때는 태블릿 없이 다음 테스트로 확인할 수 있습니다.

```sh
cargo test --locked -p gb-installer -- --include-ignored --test-threads=1
../edl-python/bin/python -m unittest discover -s tests -p test_edl_installer_bridge.py
```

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
| 고친 코드와 검사 결과가 맞지 않음 | 여러 체크아웃이 `CARGO_TARGET_DIR` 하나를 같이 쓰면 다른 쪽의 빌드 결과가 재사용될 수 있습니다. 체크아웃마다 따로 두세요. |
| 테스트 중 `another installer owns this work directory` | 설치기 테스트끼리 동시에 실행되면 드물게 생깁니다. `--test-threads=1`을 붙이세요. 실제 설치 중에 나왔다면 다른 설치기가 실행 중인지 확인하세요. |
| `EDL checkout has modifications` | `edl-host`에 바뀐 파일이 있습니다. `git -C ../edl-host status`로 확인하고 정리하세요. |
| `atomic no-replace publication requires a host adapter` | macOS가 지원하지 않는 기능입니다. Linux나 컨테이너에서 실행하세요. |
