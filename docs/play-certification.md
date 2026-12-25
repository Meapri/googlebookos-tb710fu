# TB710FU Googlebook OS: Play 인증 상태 확인과 해결 절차

작성 기준일: 2026-12-25. 실기기 없이 저장소 기록, R2/ROW 이미지 대조, 공개 문서만으로
작성했습니다. 도구 자체는 Android 에뮬레이터(`google_apis`, Play 스토어 없음)에서 실제
`adb`로 캡처·검사까지 확인했습니다. 인증 **결과**는 아직 관측되지 않았습니다.

## 1. 결론

1. **"Play 인증"은 한 가지가 아닙니다.** ① Play 스토어 접근(기기 등록), ② Play Protect
   "기기 인증됨" 표시, ③ Play Integrity API 판정, ④ ChromeOS Perks/서비스 자격의 네
   층이며, 결정 주체와 우회 가능성이 각각 다릅니다. 이 포트에서 확인된 층은 **0개**입니다.
2. **인증은 Google 서버 판정입니다.** GMS checkin이 올린 빌드 지문, 빌드 필드, 제품
   정체성, GSF ID를 Google이 자기 인증 목록과 비교합니다. 로컬 설정만으로 "인증 성공"을
   만들 수 없고, 저장소가 지금까지 "미확인"이라고 적은 것은 정확합니다.
3. **이 포트의 실제 위험은 지문 불일치입니다.** R2는 `ro.build.fingerprint`가
   `Android/desktop_system/desktop:17/...`인데 product/system_ext 지문은
   `Dell/mica/mica:17/...`, 모델은 `XPS Googlebook`입니다. 앱이 보는 `Build.*`와 checkin
   지문이 한 기기로 읽히지 않습니다. [저장소]
4. **STRONG의 첫 게이트는 `verifiedBootState=Verified(green)` + `deviceLocked=true`이고,
   락은 필요조건일 뿐입니다.** 개발 유닛은 락 상태로 테스트 키 빌드가 부팅된 관측이 있어
   green일 가능성이 있습니다. 값이 green이면 단말 **자신의** TEE keybox로 STRONG 게이트를
   통과할 수 있고, 남는 것은 하드웨어 증명 보안 수준, 최신 패치 수준, 인증된 빌드입니다.
   yellow/orange면 설정으로 켤 수 없고, 타 기기 keybox·TEE 악용은 이 저장소가 넣지
   않습니다. `capture`/`check`가 이 게이트를 `play_integrity.*` finding으로 기록합니다.
5. **그래서 목표를 층별로 정해야 합니다.** (a) Play 스토어를 쓰게 하고 인증 화면을
   관측·기록하는 것 = 이번 작업 범위, (b) 인증 표시 유지 = 지문 통일 후보 + 기기 등록 +
   재관측, (c) 무결성 필수 앱 = `verifiedbootstate`를 측정해 green이면 8.1절 게이트를
   하나씩, yellow/orange면 포기. 릴리스에는 10절 문구만 씁니다.

> **재검토(2026-12-25).** 개발 유닛(8 GB)은 `bootloader_locked=observed(true)`이면서
> `test_key_acceptance=observed(true)`입니다(`devices/lenovo-tb710fu.toml`). 즉 **락
> 부트로더로 테스트 키 서명 빌드가 부팅된 관측**이 있습니다. "테스트 키 재서명 = yellow
> 확정"은 관측이 아니라 가정이었고, 여기서 정정합니다.
>
> 12 GB 유닛의 **stock `ZUI_17.5.04.059_260327_ROW` baseline 실측**(2026-12-25):
> `ro.boot.verifiedbootstate=green`, `ro.boot.flash.locked=1`,
> `ro.boot.vbmeta.device_state=locked`, `user`/`release-keys`, `ro.debuggable=0`,
> 시스템 패치 `2026-03-05`, vendor 패치 `2025-01-05`. 락 + green은 **stock에서 확인**됐고,
> 포트에서의 값은 설치 후 같은 방법으로 읽습니다. green이면 STRONG은 구조적 불가가
> 아닙니다(8.1절).

### 근거 등급

| 표시 | 뜻 |
| --- | --- |
| **[저장소]** | 이 저장소의 코드·문서·이미지 대조에서 직접 확인 |
| **[공개]** | Google 도움말·정책 문서·공개 보도 |
| **[추정]** | 위 근거에서 추론. 실기기 확인 전에는 결론으로 쓰지 않음 |

## 2. 네 층을 섞지 말 것

| 층 | 무엇이 결정하나 | 이 포트에서 | 근거 |
| --- | --- | --- | --- |
| ① Play 스토어 접근 | GSF ID 등록 또는 인증된 빌드 지문 | 등록으로 열 수 있음. 계정당 100대 | [공개] |
| ② Play Protect "인증됨" | 서버가 `ro.build.fingerprint`와 빌드 필드를 인증 목록과 비교 | 관측만 가능. 지문 통일 후 재시도 | [공개] [추정] |
| ③ Play Integrity | 기기 무결성(검증 부팅 green·잠금·루팅 없음) + 앱 무결성 + 계정 | BASIC 조건부 가능. DEVICE/STRONG은 green이면 도달 가능(측정), yellow/orange면 불가 | [공개] [저장소] |
| ④ Perks/서비스 자격 | GSC/TPM/EC 등 크롬북 보안 하드웨어 | 하드웨어가 없음. 불가 | [저장소] |

②가 ①을 자동으로 따라오지 않습니다. 등록은 "이 계정에서 이 기기의 미인증 상태를
허용"하는 조치이고, 인증 목록에 빌드를 추가하는 조치가 아닙니다. 반대로 인증 목록에 있는
지문을 쓰면 등록 없이도 통과할 수 있지만, 이 포트는 그 목록에 없습니다. [추정]

## 3. Google이 보는 입력

| checkin 입력 | 대응 속성 | R2 관측값 | 비고 |
| --- | --- | --- | --- |
| 빌드 지문 | `ro.build.fingerprint` | `Android/desktop_system/desktop:17/CL3B.260622.276.R2/16560795:user/release-keys` | 합성 지문 |
| 빌드 ID/증분/릴리스/SDK | `ro.build.id`, `ro.build.version.incremental`, `ro.build.version.release`, `ro.build.version.sdk` | `CL3B.260622.276.R2` / `16560795` / 17 / 37 | |
| 보안 패치 | `ro.build.version.security_patch` | `2026-09-01` | |
| 빌드 성격 | `ro.build.type`, `ro.build.tags`, `ro.build.keys` | `user` / `release-keys` / `release-keys` | |
| 제품 정체성 | `ro.product.{brand,name,device,model,manufacturer}` | `/product` 모델 `XPS Googlebook`, 지문 `Dell/mica/mica` | 기본값이 어느 파티션에서 오는지가 핵심 |
| 파티션 지문 | `ro.{system,product,system_ext,vendor,odm,bootimage}.build.fingerprint` | system `Android/desktop_system/desktop`, product·system_ext `Dell/mica/mica`, vendor Android 14 | |
| 기기 식별 | GSF `android_id` (`gservices.db`) | 미확인 | 등록에 필요 |
| 앱 스택 | GMS/Play Store/GSF 버전 | Play Store·GMS·Perks 앱 탑재 확인 | 버전은 실기기에서 캡처 |
| 계정/사용자 | 메인 Android 사용자, 로그인 계정 | HSUM: 사람 사용자 ≠ 0 | [저장소] |

- R2 값의 출처는 [R2 vs stock 이미지 대조](r2-vs-stock-image-audit.md) 8절입니다.
- vendor는 Android 14/SDK 34, `ro.product.first_api_level=35`,
  `ro.board.api_level=34`로 시스템(Android 17)과 다릅니다. Treble에서 정상인 부분과
  비정상인 부분을 구분해야 합니다. 아래 검사기가 그 구분을 합니다.
- 파티션 지문 일부는 AVB 속성 서술자(`com.android.build.<partition>.fingerprint`)로도
  전달됩니다. 이 저장소는 재서명 시 기존 서술자를 보존합니다
  ([gb-avb](../crates/gb-avb/src/lib.rs)). 지문을 바꾸려면 vbmeta 재서명이 필요하고,
  이는 부팅 수용성·롤백과 함께 다뤄야 합니다.

## 4. 도구

세 개의 하위 명령이 있습니다. 모두 오프라인이며, `capture`만 기기를 읽습니다.

```sh
# 1) 기기에서 증거 수집 (읽기 전용; GSF ID는 --allow-root일 때만)
python3 scripts/play-certification.py capture -s SERIAL --allow-root --out artifacts/play-certification/after-r2
#    Play 스토어 > 프로필 > 설정 > 정보 > Play 프로텍트 인증 화면을 직접 연 뒤:
python3 scripts/play-certification.py capture -s SERIAL --allow-root --ui-dump --out .../with-ui

# 2) 오프라인 검사: getprop 덤프, build.prop 후보, 캡처 디렉터리
python3 scripts/play-certification.py check --props candidate-build.prop
python3 scripts/play-certification.py check --capture artifacts/play-certification/after-r2 --quiet
python3 scripts/play-certification.py check --props candidate.prop --expect expect.props --out result.json

# 3) 등록 안내 출력 (네트워크 접속 없음)
python3 scripts/play-certification.py register --capture artifacts/play-certification/after-r2
```

### 4.1 `capture`

| 산출물 | 내용 |
| --- | --- |
| `capture.json` | 정규화된 속성, 패키지/버전, 설정, 사용자, 판정(finding) 목록 |
| `report.md` | 사람이 읽는 표와 다음 단계. 비밀 값 없음 |
| `raw/*.txt` | 단계별 원문. 시리얼·MAC·계정 주소는 마스킹 |
| `status.tsv` | 단계별 `ok/partial/denied/absent/empty/timeout/error` |
| `private/gsf-id.txt` | GSF ID 원문, 파일 0600, 디렉터리 0700. Git 제외 경로(`artifacts/`) |

- 기본은 읽기 전용입니다. `--ui-dump`만 `/data/local/tmp`에 임시 XML 1개를 쓰고 지웁니다.
  `input`/`tap`/`setprop`/`remount`/`push`는 하지 않습니다.
- `--allow-root`는 이미 root인 adbd에서 `gservices.db`를 읽을 때만 씁니다. 스스로
  `adb root`나 `su`를 실행하지 않습니다.
- 판정 등급: `pass`, `fail`, `warn`, `info`, `unknown`. **`unknown`은 통과가 아닙니다.**
- 종료 코드: 0 전부 통과, 2 남은 finding/미관측, 1 도구 오류.
- Play Store 화면 문자열은 `com.android.vending` 패키지의 uiautomator 덤프에서만 읽고,
  화면이 다르거나 문구가 없으면 `unknown`으로 남깁니다. 영어·한국어·일본어 문구를
  구분합니다.

### 4.2 `check`

- `ro.build.fingerprint`를 8개 필드로 분해해 `ro.build.*`와 비교합니다. 불일치는 `fail`.
- 앱이 실제로 보는 기본값(`ro.product.brand/name/device`)과 합성 지문을 비교합니다.
  여기가 갈라지면 `fail`입니다.
- system/product/system_ext 지문은 합성 지문·빌드 필드와 비교해 다르면 `warn`입니다.
  vendor/odm/bootimage는 자기 빌드가 정상이므로 `user`/`release-keys`만 확인하고 나머지는
  `info`로 기록합니다. 지문이 없는 odm/bootimage도 `info`입니다.
- 하드닝(`user`, `release-keys`, `ro.debuggable=0`, `ro.secure=1`, `ro.adb.secure=1`)과
  verified boot 상태를 따로 판정합니다.
- `--props`만 주면 기능/패키지/화면은 `unknown`으로 남고 종료 코드에 반영하지 않습니다.
  `--capture`를 주면 캡처의 관측값까지 반영합니다.

### 4.3 `register`

GSF ID를 16자리 16진수로 정규화해 보여주고, 계정 등록 절차를 출력합니다. 등록 페이지를
대신 열지 않고, 계정 자격 증명을 다루지 않습니다.

### 4.4 검증 범위

- 가짜 `adb`로 캡처 전 과정(파싱, 마스킹, 파일 권한, 보고서)을 테스트합니다.
  `python3 -m unittest discover -s tests -p test_play_certification.py` (30개).
  `scripts/check.sh`에 포함했습니다.
- 실제 `adb`로 Android 16 에뮬레이터에서 캡처·검사를 실행해 `getprop`, root GSF 읽기,
  마스킹, 0600 권한을 확인했습니다.
- **확인하지 못한 것:** Play 스토어가 설치된 기기의 인증 화면 문구, 실제 GMS checkin
  응답, Play Integrity 판정, TB710FU 실기기 값.

## 5. 현재 R2에서 저장소로 판정할 수 있는 것

| 항목 | 값/상태 | 판정 | 근거 |
| --- | --- | --- | --- |
| 빌드 성격 | `user` + `release-keys` | 하드닝 통과 | [저장소] |
| 빌드 지문 일관성 | system과 product/system_ext 지문이 다름 | **불일치** | [저장소] |
| verified boot | stock 059: **green + locked** (실측, 2026-12-25). 포트(R2) 값은 미측정. 개발 유닛은 락 + 테스트 키 빌드 부팅 관측 | 포트 값이 green이면 STRONG 도달 가능, yellow/orange면 불가 | [저장소] |
| GSC/TPM | 커널 `CONFIG_TCG_TPM is not set`, gscd 대기만 남음 | Perks 불가 | [저장소] |
| GMS/Play Store | 양쪽 모두 탑재, `device_id_attestation`·keystore 선언 있음 | 앱 탑재는 충분, 서버 판정과 별개 | [저장소] |
| 인증 표시 | 관측 없음 | **미확인** | [저장소] |

즉 "인증된다/안 된다"가 아니라 **"checkin 입력이 한 기기로 읽히지 않고, 인증 화면을 관측한
적이 없다"**가 현재 사실입니다.

## 6. 실행 순서

0. **stock ZUI에서 먼저 캡처합니다.** 설치 후에는 되돌릴 수 없습니다.
   `capture -s SERIAL --allow-root --out .../stock`. GSF ID와 지문을 baseline으로 남깁니다.
1. 설치 후 같은 명령으로 `.../after-r2`를 캡처합니다. Play 스토어 인증 화면을 직접 열고
   `--ui-dump`로 한 번 더 캡처합니다.
2. finding을 세 갈래로 나눕니다.
   - `fingerprint.*`, `product.*` 등 정체성 → 6.1
   - `play_protect_certification` = `uncertified`/`unknown` → 7
   - `ro.boot.verifiedbootstate` = `green` → 8.1절 남은 게이트(증명서 수준·패치·지문·GMS) 진행
   - `yellow`/`orange` → 8 (해결이 아니라 한계 선언. 타 기기 keybox는 넣지 않음)
3. 후보 빌드는 설치 전에 `check --props`로 검사합니다. `fail`이 0이 되기 전에는 굽지
   않습니다.
4. 설치·재캡처 후 결과를 릴리스 노트에 기록합니다(10절 문구).
5. GMS 업데이트, 공장 초기화, GMS 데이터 삭제 후에는 GSF ID가 바뀌므로 다시 캡처하고
   필요하면 다시 등록합니다.

### 6.1 지문 통일(identity unification) 선택지

| 선택 | 내용 | 이득 | 위험 |
| --- | --- | --- | --- |
| A. 도너 유지 | `ro.product.build.fingerprint`/`ro.product.*`를 합성 지문(`Android/desktop_system/desktop`)에 맞춤 | 앱이 보는 정체성이 한 벌이 됨 | 도너 하드웨어 전용 오버레이·기능이 깨질 수 있음. product 파티션 재서명 필요 |
| B. 태블릿 정체성 | 모든 지문을 `Lenovo/TB710FU/...`로 통일 | 사용자에게 정직한 표시 | 인증 목록에 없음이 거의 확실. 등록 경로만 남음 |
| C. 타 기기 지문 차용 | 인증된 다른 기기 지문 복제 | 서버 통과 가능성 [추정] | 정책 위반·기기 무결성 검사 실패·업데이트 시 깨짐. 이 저장소는 채택하지 않음 |

- 어느 쪽이든 **합성 지문과 `ro.build.*` 필드가 정확히 일치해야** 합니다. 일부만 바꾸면
  지금보다 나빠집니다(체크기가 `fail`로 잡습니다).
- 지문 변경은 AVB 속성 서술자와 vbmeta 재서명을 동반합니다. 롤백 인덱스·부팅 수용성은
  [설치 안내서](../releases/alpha1/INSTALL.md)의 제약을 그대로 따릅니다.
- 통일 후에도 서버가 `uncertified`를 유지할 수 있습니다. 그래서 7절 등록은 별개로
  필요합니다. [추정]

## 7. 기기 등록 (GSF ID)

1. 태블릿에서 그 기기를 소유할 Google 계정으로 로그인합니다(메인 사용자).
2. Play 스토어를 한 번 열어 GMS checkin이 돌게 합니다.
3. 그 계정으로 <https://www.google.com/android/uncertified> 에 GSF ID를 입력합니다.
4. 몇 분 뒤 Play 스토어 > 프로필 > 설정 > 정보 > Play 프로텍트 인증을 확인합니다.
5. `capture --ui-dump`로 화면을 증거로 남깁니다.

주의:

- 등록은 **계정 단위**입니다. 다른 계정으로 로그인하면 그 계정에서는 다시 미인증입니다.
- 계정당 100대 한도가 있습니다. [공개]
- GSF ID는 기기 식별자입니다. 저장소·이슈·스크린샷에 원문을 올리지 않습니다. 도구는
  `private/gsf-id.txt`(0600)에만 남기고 `capture.json`에는 해시만 넣습니다.
- 공장 초기화나 GMS 데이터 삭제로 GSF ID가 바뀌면 등록도 다시 해야 합니다.
- 등록은 "인증"이 아니라 "미인증 기기 허용"입니다. ②의 표시가 바뀌는지는 **관측해야**
  알 수 있습니다.

## 8. Play Integrity

| 판정 | 요구(공개 기준) | 이 포트 |
| --- | --- | --- |
| `MEETS_BASIC_INTEGRITY` | 앱 변조 없음, 기기 기본 무결성(루팅·디버그 빌드·언락 회피) | `user/release-keys`·무루팅이면 가능성. yellow/orange면 실패 가능 [추정] |
| `MEETS_DEVICE_INTEGRITY` | verified boot green, Play 인증 기기 | `verifiedbootstate=green`이면 가능성. yellow/orange면 불가 |
| `MEETS_STRONG_INTEGRITY` | 하드웨어 키 증명, 최신 패치, 강한 무결성 | green이면 단말 자체 keybox로 도달 가능. 패치 수준(2025-01-05 vendor)·지문 통일이 관건 |

- keybox(하드웨어 키 증명 재료)를 다른 기기에서 복제하는 방식은 타인 자격 도용이고,
  Google이 차단·폐기합니다. 이 저장소는 그 경로를 넣지 않습니다.
- 은행·결제·일부 게임은 DEVICE/STRONG을 요구합니다. 이 포트에서 동작을 보장할 수 없고,
  "우회"를 릴리스 기능으로 약속해서도 안 됩니다.

### 8.1 "부트로더가 락인데 왜 STRONG이 안 되나" — 재검토 결과

**락은 필요조건이지 충분조건이 아닙니다.** 키 증명서에는 두 값이 따로 들어갑니다.

- `deviceLocked`: 부트로더가 잠겼는가 (true/false)
- `verifiedBootState`: 부팅 이미지를 **부트로더가 신뢰하는 키**로 검증했는가
  (Verified=green, SelfSigned=yellow, Unverified=orange, Failed=red)

`deviceLocked=true`여도 서명 키가 부트로더의 신뢰 키와 다르면 Verified가 아닙니다. Google의
DEVICE/STRONG은 증명서의 `verifiedBootState=Verified`를 요구합니다.

이 저장소의 관측은 다음과 같습니다.

- 8 GB 개발 유닛: `bootloader_locked=observed(true)` + `test_key_acceptance=observed(true)`
  — "Development-signed builds booted on the tested unit"
  ([lenovo-tb710fu.toml](../devices/lenovo-tb710fu.toml)).
- 12 GB 유닛 **stock 059 실측**: `verifiedbootstate=green`, `flash.locked=1`,
  `vbmeta.device_state=locked` (2026-12-25 baseline capture). 이는 **stock 체인**이 OEM 키로
  검증된다는 뜻이고, 락 상태 자체는 확인된 것이다. 포트(R2)는 테스트 키로 재서명하므로
  green/yellow는 **포트 부팅 후** 같은 명령으로 읽어야 한다.

즉 **락 상태에서 AOSP 테스트 키 서명 빌드가 부팅됐다**는 사실이 이미 있습니다. 해석은 둘입니다.

- (a) 개발 유닛 부트로더가 테스트 키를 신뢰(융합 키 해시가 테스트 키, 또는 개발 퓨즈) →
  `verifiedBootState=green`, TEE 증명서도 Verified → **STRONG 첫 게이트 통과**
- (b) 커스텀 키 등록·검증 완화 → yellow/orange → STRONG 불가

어느 쪽인지는 다음 한 줄로 갈립니다. 8 GB 유닛 값은 아직 저장소에 없습니다.

```sh
adb shell 'getprop ro.boot.verifiedbootstate; getprop ro.boot.flash.locked; getprop ro.boot.vbmeta.device_state'
```

| `ro.boot.verifiedbootstate` | `ro.boot.flash.locked` | 의미 | STRONG |
| --- | --- | --- | --- |
| `green` | `1` | 락 + 신뢰 키로 전 파티션 검증 | 첫 게이트 통과. 나머지 측정 |
| `yellow` | `1` | 락 + 사용자 등록 키 | 불가 (Verified 아님) |
| `orange` | `0` | 언락 | 불가 |
| `red`/빈값 | | 검증 실패·미확인 | 불가/미확인 |

#### green일 때 남는 게이트 (전부 측정 항목)

| 게이트 | 기대/현재 | 확인 방법 |
| --- | --- | --- |
| 하드웨어 키 증명 | SM8650 KeyMint v3, `attestationSecurityLevel` = TEE/StrongBox, 체인이 Google 하드웨어 증명 루트. 단말 **자신의** keybox이므로 다른 기기 keybox가 필요 없음 [추정] | 키 증명서 프로브(아래) |
| 최신 패치 수준 | OS 패치(`ro.build.version.security_patch`): stock은 `2026-03-05`(빌드일 2026-03-27보다 22일 전), R2는 `2026-09-01`(빌드일보다 38일 전) → 통과 예상. `vendorPatchLevel`은 stock과 R2 모두 `2025-01-05`로 오래됨 → stock에서도 같은 값이므로 이것만으로 갈리지는 않음. verdict가 가중하는지는 측정 | `play_integrity.patch_level`(OS, warn 가능), `play_integrity.vendor_patch_level`(info) |
| 인증된 빌드 | 지문 불일치(`Dell/mica` vs `Android/desktop_system`)와 인증 미확인 | 6.1절 지문 통일 + 7절 등록 |
| 계정/GMS | GMS 최신, Play 스토어(Phonesky) 설치, 메인 사용자 로그인, Play Protect | `capture`의 `packages`, `ui`, `accounts_google` |
| 무루팅·무디버그 | `user`/`release-keys`, `ro.debuggable=0`, no root | `capture`의 하드닝 finding |

증명서는 TEE가 서명하므로 OS 프로퍼티만 바꿔 green으로 만들 수 없습니다(일부 KeyMint
HAL이 `ro.boot.*`를 읽는다는 보고가 있으나 [추정], 루트·후킹 자체가 무결성 판정을 깨뜨려
일반해법이 아닙니다).

#### 정리

- **green이면:** STRONG은 구조적 불가가 아닙니다. 단말 자체 keybox로 첫 게이트를 통과하고,
  지문 통일 + 패치 수준(가능하면 최신 vendor로) + GMS 상태를 맞춘 뒤 프로브로 측정합니다.
- **green이면(포트):** 8 GB 유닛처럼 락 상태로 테스트 키 빌드를 신뢰하는 개발 부트로더면
  포트도 green을 보고합니다. 이 경우 남는 관문은 (1) 증명서 레코드의 하드웨어 보안 수준,
  (2) OS 패치 수준, (3) 지문/빌드 일치, (4) Play 스토어 상태입니다. **stock의 green은 그
  유닛의 락 상태 확인일 뿐, 포트의 green을 대신하지 않습니다.**
- **yellow/orange면:** 설정으로 켤 수 없습니다. 타 기기 keybox 주입(타인 자격 도용·폐기),
  TEE 취약점 악용은 이 저장소가 넣지 않습니다.
- `capture`/`check`는 green+locked일 때 `play_integrity.verified_boot=pass`, `device`/`strong`은
  `unknown`(측정 필요)으로, yellow/orange일 때는 `info`(예측 불가)로 기록합니다.
  OS 패치가 빌드보다 365일 이상 오래되면 `play_integrity.patch_level=warn`이고, vendor 패치는
  별도로 `play_integrity.vendor_patch_level`(오래되면 `info`)로 기록합니다.

### 8.2 증명서 프로브로 측정할 값

Play Integrity 체커 앱이나 저장소 APK 프로브로 다음을 덤프해 릴리스 밖 기록으로 남깁니다.

- 증명서 체인 루트, `attestationSecurityLevel`
- `verifiedBootState`, `deviceLocked`
- `osVersion`, `vendorPatchLevel`, `bootPatchLevel`
- 서명 알고리즘·키 크기, `attestationChallenge`가 앱 nonce와 일치하는지

이 값들이 STRONG의 하드웨어 절반을 그대로 보여 줍니다. `BASIC`/`DEVICE`/`STRONG` verdict는
Play Integrity API 체커 앱 결과를 `capture --ui-dump`로 함께 남깁니다.

## 9. 하지 말 것 / 흔한 오해

- `ro.debuggable=0`만 바꿔도 인증되지 않습니다. 서버는 지문과 빌드 필드를 함께 봅니다.
- 지문만 바꾸면 `ro.build.*`와 어긋나 오히려 불일치가 커집니다.
- Play 스토어 캐시/데이터만 지우면 해결된다는 말은 근거가 없습니다. 데이터 삭제는 GSF ID를
  바꿔 등록을 무효화할 수 있습니다.
- checkin/서버 응답을 프록시로 위조하는 방식은 계정 정지·정책 위반 위험이 있어 다루지
  않습니다.
- "Play 스토어가 열린다"와 "인증됨"은 다릅니다. 릴리스 문구에서 섞지 않습니다.

## 10. 릴리스 노트에 쓸 문구

관측한 것만 씁니다. 셋 중 하나입니다.

- 미관측: `Play 인증: 미확인. scripts/play-certification.py capture로 확인 필요.`
- 등록만: `Play 스토어: GSF ID 등록으로 사용 가능. Play Protect 인증 표시: <관측값>.`
- 인증 표시 확인: `Play Protect 인증: <화면 문구> (YYYY-MM-DD, GMS <버전>). Play Integrity
  verdict: BASIC <값>, DEVICE <값>, STRONG <값> (측정일, verifiedBootState <값>).`

## 11. 재현 체크리스트

- [ ] stock ZUI에서 `capture --allow-root` (GSF ID + 지문 baseline)
- [ ] 설치 후 `capture --allow-root`, 이어서 `--ui-dump`
- [ ] `check --capture`로 `fail` 0 확인, 남은 `warn/unknown` 목록화
- [ ] 정체성 불일치면 6.1 후보를 `check --props`로 사전 검증
- [ ] `uncertified`면 7절 등록, 지연 후 재관측
- [ ] `ro.boot.verifiedbootstate`/`ro.boot.flash.locked` 기록
- [ ] green이면 8.1~8.2절 게이트 측정(증명서 프로브 + 패치 수준), yellow/orange면 한계 문구 확정
- [ ] [KNOWN_ISSUES](../releases/alpha1/KNOWN_ISSUES.md)와 README의 인증 문구를 관측값으로
      갱신 (관측 전에는 "미확인" 유지)

관련 문서: [R2 vs stock 이미지 대조](r2-vs-stock-image-audit.md),
[Phone Link 분석](phone-link-analysis.md), [주변기기 브링업 계획](bringup-peripherals-plan.md).
