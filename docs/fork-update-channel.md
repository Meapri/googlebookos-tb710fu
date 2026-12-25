# TB710FU 포크 업데이트

이미 포트를 사용 중인 태블릿에서 `Meapri/googlebookos-tb710fu`의 다음 릴리스로
옮기는 절차입니다. Mac 또는 Linux에서 패키지를 검사하고 기존 EDL 설치기로
기기별 이미지를 준비합니다. **업데이터가 플래시, 초기화, 재부팅을 실행하지 않습니다.**
Googlebook 기기용 공식 OTA는 받거나 적용하지 마세요. `blocks_donor_ota`는 이
채널의 입력 제한입니다. 태블릿의 시스템 업데이트 서비스는 변경하지 않습니다.

## 시작 전에

- Lenovo **TB710FU**, Android 16 글로벌 순정 기반 `ZUI_17.5.04.059_260327_ROW`
  (`BP2A.250605.031.A3`), 활성 슬롯 **A**가 모두 일치해야 합니다. 상속된 커널의
  부팅 이미지 지문에는 Android 15가 표시됩니다. 순정에서 처음 포트로 옮길 때는
  [클린 설치 안내](../releases/alpha1/INSTALL.md)를 따르세요.
- 현재 설치에 사용했던 **원본 릴리스 폴더**와 배포자가 별도 경로로 인증한
  `fork-update.json`의 SHA-256을 보관하세요. 설치 후의 `work/images`에는 기기별
  서명이 들어가므로 비교에 쓸 수 없습니다. 현재 버전을 확인할 수 없으면 중단하세요.
- 순정 전체 백업, 개인 데이터 백업, 검증된 EDL 복구 방법을 준비하세요.
  `userdata`에 직접 쓰지 않아도 OS 버전에 따라 암호화된 데이터나 앱을 열지 못할 수
  있습니다. 배포자가 이 버전 조합에서 기존 데이터로 부팅·잠금 해제를 확인했는지 확인하세요.
- [호스트 준비](dev-workflow-macos.md)에 따라 Rust, Cargo와 설치 도구를 준비하세요.
  GitHub에서 직접 받을 때만 `gh`가 필요합니다. 아래 명령은 신뢰하는 포크 체크아웃
  루트에서 실행합니다. 패키지는 다른 프로세스가 수정하지 않는 개인 폴더에 두세요.

## 1. 릴리스 검사 및 변경점 확인

예시는 Alpha 1 R2에서 `port-2`로 업데이트한다고 가정합니다. 태그와 해시는 실제
배포값으로 바꾸세요. `PIN`은 미리 신뢰한 서명 키로 검증한 태그 메시지 등에서
확인합니다. 다운로드한 파일에서 방금 계산한 해시만으로는 배포자를 확인할 수 없습니다.
서명 태그를 쓰는 경우 `git verify-tag --verbose "$tag"`로 서명자와 메시지를 확인하고,
서명 키의 지문이 사전에 확인해 둔 배포자 지문과 일치할 때만 그 값을 사용하세요.

```sh
assets="$HOME/Workspace/personal/tb710fu-assets"
current="$assets/releases/alpha1-r2-device"
tag=port-2
next="$assets/releases/$tag"
PIN='배포자가 별도로 인증한 소문자 64자리 SHA-256'

./scripts/update-fork.sh check "$current"
./scripts/update-fork.sh check --tag "$tag" "$next" --sha256 "$PIN"
./scripts/update-fork.sh plan "$current" "$next" --sha256 "$PIN"
```

- 이미 받았다면 다운로드 행 대신 `./scripts/update-fork.sh check "$next" --sha256 "$PIN"`을
  실행하세요. [태그 다운로드](https://cli.github.com/manual/gh_release_download)는 포크
  저장소로 고정되며 새 폴더만 사용합니다. 실패한 다운로드 폴더는 설치에 쓰지 마세요.
- 최초 기준인 R2에만 포크 매니페스트가 없습니다. **버전 1**은 릴리스 ID가
  `googlebookos-tb710fu-alpha1-r2-device-20261021`이고 `SHA256SUMS`의 SHA-256이
  `f2e5e58fe36f4c18167ce6fabc33a729d93251bfae6b35444f4477f7998d7c04`인
  원본 세트에 예약했습니다. 폴더명으로 버전을 추정하지 않습니다.
- **현재 버전도 포크 릴리스이면** `plan` 및 `prepare`에 `--current-sha256 "$OLD_PIN"`을
  추가하세요. `check`와 `plan`에서 해시를 생략하면 포크 파일 간 무결성만 검사합니다.
  `prepare`는 양쪽의 신뢰할 수 있는 해시가 필요합니다. R2는 위 값을 내장합니다.
- `plan`은 두 폴더에서 gzip을 해제하며 계산한 원본 SHA-256을 비교합니다.
  압축 방식만 달라져도 변경 수는 0입니다. 기기에 연결하지 않으므로 실제 설치 상태는
  확인하지 못합니다. 변경이 전혀 없으면 `prepare`가 중단됩니다.

**R2 호환성 주의** — R2의 `init_boot`, `vendor_boot`, `vendor`, `system`,
`product`, `system_ext`는 AVB 알고리즘 값이 0이며 각 디스크립터가 상위
`vbmeta` 또는 `vbmeta_system`과 일치합니다. R2를 **이전 버전**으로 비교할 수 있습니다.
다만 `3e7b749`의 [설치 준비 코드](../crates/gb-installer/src/lib.rs#L354-L365)는 **대상**
이미지 9개 모두에 [개별 서명 검사](../crates/gb-installer/src/avb.rs#L53-L57)를 적용합니다.
실제 R2 파일을 이 판독기에 넣으면 위 6개가 거부됩니다. `check`는 해시와 AVB 구조를
검사하며, AVB 서명 검증과 기기별 호환성 판단은 설치기가 수행합니다. 설치기가 중단하면
검사를 끄거나 원본 템플릿을 직접 쓰지 마세요.

## 2. 기기별 준비 및 검토

[EDL 준비와 probe](../releases/alpha1/INSTALL.md#1-read-the-tablet-identity)를 따라
대상 태블릿 한 대만 연결하고 UFS 일련번호를 기록하세요. ADB 일련번호와 다릅니다.
작업 폴더는 아직 존재하지 않는 경로를 지정하세요. 설치기 인수는 `--` 뒤에 둡니다.

```sh
ufs='probe로 읽은 UFS 일련번호'
work="$assets/install-work/$tag-$ufs"
./scripts/update-fork.sh prepare "$current" "$next" --sha256 "$PIN" -- \
  --work "$work" --serial "$ufs" \
  --edl-client "$assets/edl-host" --loader "$assets/stock/xbl_s_devprg_ns.melf" \
  --python "$assets/edl-python/bin/python" \
  --root-key "$assets/keys/testkey_rsa4096.pem" \
  --system-key "$assets/keys/testkey_rsa2048.pem" \
  --avbtool third_party/avb/avbtool.py
```

`prepare`는 두 릴리스 폴더와 작업 경로가 겹치지 않는지 확인합니다. 패키지와 버전
검사를 다시 수행하고 `scripts/install/install.sh prepare`에 대상 패키지를
넘깁니다. 설치기는 기기의 GPT·LP, 슬롯, 서명된 부팅 체인을 읽고 호스트에만 준비
결과를 저장합니다. 성공한 경우에만 `install-plan.json`에서 UFS 일련번호, 슬롯,
쓰기 범위, 백업 해시와 롤백 값을 확인하고 다음 명령으로 오프라인 미리보기를 합니다.

```sh
./scripts/install/install.sh flash --work "$work" --serial "$ufs"
```

변경 수와 관계없이 실제 쓰기는 `system_a`, `product_a`, `system_ext_a`, `vendor_a`,
`boot_a`, `init_boot_a`, `vendor_boot_a`, `vbmeta_system_a`, `vbmeta_a` 총 9개입니다.
`userdata`, `persist`, `metadata`, `modem`, 슬롯 B, GPT 및 LP 메타데이터는 보존합니다.
변경 목록을 부분 플래시 명령으로 사용하지 마세요.

실제 쓰기와 재부팅은 [설치 안내 3–4절](../releases/alpha1/INSTALL.md#3-review-write-and-verify)에서
각각 직접 진행합니다. **기존 데이터 보존 업데이트에서는 클린 설치용 공장 초기화를
실행하지 마세요.** 쓰기가 실패하면 EDL 상태를 유지하고 `flash-journal.json`의
`pending`을 확인하세요. 자동 재시도나 자동 복구가 없습니다. 기기 측 해시 검증과
재부팅 후에는 기존 사용자의 잠금 해제, 파일과 앱, 주변기기를 직접 확인하세요.

## 3. 포트 버전과 AVB 롤백 보호

포트 버전은 양의 정수입니다. 현재 버전이 대상의 `minimum_compatible_port_version`보다
낮으면 중단합니다. 같은 버전의 다른 패키지, 재사용한 릴리스 ID, 바뀐 파티션 크기,
다른 순정 기반은 거부합니다.

다운그레이드는 기본 차단됩니다. 데이터 호환성을 사전에 검증한 예외에 한해서만
**현재 설치된 릴리스를 만들 때** `manifest` 명령에 `--rollback-to-sha256 "$OLDER_PIN"`을
넣어 정확히 한 대상을 지정합니다. 양쪽 해시와 최소 버전 조건을 만족하고 작업자가
`plan`과 `prepare`에 각각 `--allow-downgrade`를 추가해야 합니다. 배포된 매니페스트를
수정하면 신뢰한 해시가 깨집니다.

이 예외는 [AVB 롤백 보호](https://android.googlesource.com/platform/external/avb/+/refs/heads/main/README.md#Rollback-Protection)에
아무런 영향을 주지 않습니다. 배포 이미지는 인덱스와 플래그가 0인 템플릿입니다.
설치기는 해당 태블릿의 `vbmeta_a`, `vbmeta_system_a`, `boot_a`가 선언한 값을 각자의
위치에 따로 복사합니다. R2의 위치 번호는 각각 0, 2, 3입니다. 이 번호는 인덱스 값과
다릅니다. 계획의 출처가 해당 기기의 읽기 결과와 다르거나 위치가 달라졌으면 중단하세요.
1을 더하거나 다른 기기 값을 가져오지 마세요. 보호 저장소의 실제 하한은 알 수 없으며
이미 올라간 하한을 되돌릴 수 없습니다. 검사 통과만으로
부트로더의 키 수락이나 부팅 성공을 보장할 수 없습니다.

## 4. 포크 릴리스 만들기

1. Linux에서 [기존 패키저](../crates/gb-build/examples/prepare_rom_release.rs)의
   [요청 형식](../crates/gb-build/src/rom_release.rs)에 맞춰 새 `release-request.json`을
   준비합니다. `id`에는 새 Git 태그와 같은 값, `device`에는 `TB710FU`, `source_commit`에는
   전체 커밋 ID를 넣습니다. `images`에는 위 9개 이름에서 `_a`를 뺀 키마다 원본 템플릿의
   `path`, `bytes`, `sha256`을 지정합니다. 포함할 문서가 없으면 `documents`에는 빈 객체를
   넣습니다. `metadata`에 필요한 값은 다음과 같습니다.

```json
{
  "target_stock_fingerprint": "Lenovo/TB710FU/TB710FU:16/BP2A.250605.031.A3/ZUI_17.5.04.059_260327_ROW:user/release-keys",
  "supported_slots": ["a"],
  "installation": {
    "transport": "edl_only",
    "requires_device_personalization": true,
    "automatic_reset": false
  },
  "avb": { "template_index": 0, "flags": 0 }
}
```

2. 새 출력 폴더에 패키징한 뒤 포크 매니페스트를 한 번만 만듭니다. 아래의 `2 1`은
   버전 2가 버전 1부터의 업데이트를 지원한다는 뜻입니다. 마지막 인수로 이전 릴리스
   폴더를 패키저에 넘기면 동일한 원본 해시의 압축 파일을 재사용할 수 있습니다.

```sh
tag=port-2
out="../releases/$tag"
cargo run --locked --release -p gb-build --example prepare_rom_release -- \
  ../release-request.json "$out"
./scripts/update-fork.sh manifest "$out" 2 1 \
  --notes-url "https://github.com/Meapri/googlebookos-tb710fu/releases/tag/$tag"
./scripts/update-fork.sh check "$out"
```

[포크 매니페스트](../crates/gb-build/src/update_channel.rs)는 `SHA256SUMS` 자체의
해시와 원본 9개 해시, 기기·버전 조건, `preserves_userdata: true`와
`blocks_donor_ota: true`를 기록합니다. `SHA256SUMS`는 `manifest.json`,
`IMAGES_SHA256SUMS`, 압축 이미지 9개와 포함한 문서·소스 파일을 모두 한 번씩
포함합니다. 순환 참조를 피하려면 `fork-update.json`을 여기에 추가하지 마세요.
목록에 없는 파일, 심볼릭 링크, 하위 폴더도 허용되지 않습니다.

3. 출력된 매니페스트 SHA-256과 지원하는 이전 버전을 서명된 태그 메시지 등 별도
   인증 경로에 기록하세요. 새 태그가 올바른 소스 커밋을 가리키는지 확인한 후
   **재배포 권한이 확인된 파일만** 올리세요. R2에는 Google·Lenovo 독점 펌웨어가
   포함되며 원본은 재배포 허가가 문서화되지 않았다고 명시합니다. 권한이 불확실하면
   개인 폴더에서만 검사하세요. 키, 프로그래머, 기기별 준비 결과와 백업은 제외합니다.

```sh
gh release create "$tag" "$out"/* --repo Meapri/googlebookos-tb710fu \
  --verify-tag --draft --title "$tag" --notes-from-tag
```

[GitHub 릴리스 초안](https://cli.github.com/manual/gh_release_create)의 자산과 해시,
실기기 검증 범위, 복구 절차를 검토한 뒤 공개하세요. 공개 후 빈 경로로 다시
`check --tag`를 실행해 배포된 파일도 독립적으로 확인합니다.
