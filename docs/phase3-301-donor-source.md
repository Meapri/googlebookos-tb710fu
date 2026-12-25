# Phase 3-A: Dell `mica` Googlebook OS 최신 공식 복구 이미지 (`17.CL3B.260622.301.R2`) 출처 및 검증 보고서

- **작성일**: 2026-12-25 (UTC 10:13 기준 실측)
- **대상 작업 공간**: `googlebookos-tb710fu` (현재 포트 기준: `Dell/mica/mica` `17.CL3B.260622.276.R2` / 빌드 `16560795`)
- **결론 요약**:
  1. 최신 공식 Dell XPS Googlebook (`mica`) 복구 이미지는 **`17068098_CL3B.260622.301.R2`** (`17.CL3B.260622.301.R2`, 2026-12-07 게시, 브랜치 `arsp-26Q3-desktop-release`, Apps Lab 포함 2026년 12월 피처 드롭)이며, Google 공식 CDN(`dl.google.com`)에서 **직접 HTTP 200 다운로드 가능**합니다.
  2. Googlebook OS 복구 카탈로그는 기존 ChromeOS `recovery2.json`이 아니라 별도의 공식 피드 **`https://dl.google.com/dl/edgedl/device/recovery/production_recovery.json`**에서 배포됩니다.
  3. 원격 HTTP Range 요청으로 ZIP64 중앙 디렉터리와 GPT 헤더를 무다운로드 검증한 결과, **`301.R2` (`17068098`)는 `276.R2` (`16560795`)와 100% 동일한 ZIP64 + 38파티션 GPT + 12 GiB `super` 레이아웃**을 사용합니다 (`android-desktop_signed_recovery_image.bin`, 19,230,966,272 B). 기존 `gb donor inspect` 및 `extract_zip_member` / `extract_gpt_partition` 파이프라인과 구조적으로 즉시 호환됩니다.
  4. 업스트림 `bangprovn/googlebookos-tb710fu`는 우리 포크의 `main`(`6687cbff`, 2026-11-14) 이후 신규 `main` 커밋·릴리스·`301.R2` 리베이스 도구가 없습니다.

---

## 1. 공식 복구 매니페스트 및 전체 Googlebook OS 빌드 현황

### 1.1 공식 피드 위치 검증

| 피드 URL | HTTP 상태 | 비고 |
| --- | --- | --- |
| `https://dl.google.com/dl/edgedl/device/recovery/production_recovery.json` | **200 OK** (2,497 B) | **공식 Googlebook OS 스테이블 매니페스트** (`Last-Modified: Tue, 15 Dec 2026 20:26:30 GMT`, `ETag: "7532de8"`) |
| `https://dl.google.com/device/recovery/production_recovery.json` | **200 OK** (2,497 B) | 위 피드와 바이트 단위 동일 (`ETag: "7532de8"`) |
| `https://dl.google.com/dl/edgedl/chromeos/recovery/recovery2.json` | 200 OK (2,564 항목) | 기존 ChromeOS 전용. `mica` 등 Googlebook OS 항목 **없음** |
| `https://dl.google.com/dl/edgedl/chromeos/recovery/recovery.json` | 200 OK (728 항목) | 기존 ChromeOS 전용. Googlebook OS 항목 **없음** |
| `.../device/recovery/{beta,dev,canary,staging}_recovery.json` | 404 Not Found | 공개 비스테이블 채널 피드 미제공 |
| `https://cros.tech/googlebooks/` 및 `https://cros.tech/googlebook/mica/` | 200 OK | 2026-12-25T09:34:35Z 갱신. 위 공식 피드와 동일 빌드(`17068098`) 추적 |

> **최신성 확인**: 2026-12-25 기준 `production_recovery.json` 및 `cros.tech` 모두 `17068098_CL3B.260622.301.R2`가 최신 공개 스테이블 복구 빌드이며, 미출시/추정 ARM64 코드명(`sapphire`, `quenbi`, `bluey`, `purin` 등)에 대한 `dl.google.com/device/recovery/<board>-user/17068098/recovery.zip` 요청은 모두 HTTP 404를 반환했습니다.

### 1.2 공식 `production_recovery.json` 등록 전체 기기 (5종) 및 이전 `276.R2` 비교

모든 5종 기기의 현행 공식 채널은 `STABLE`, 브랜치는 `arsp-26Q3-desktop-release`, 빌드 식별자는 `17068098_CL3B.260622.301.R2`입니다.

| 코드명 (`target`) | 모델명 | 아키텍처 / 플랫폼 | ZIP 크기 (`Content-Length`) | 압축 해제 크기 (`filesize`) | 매니페스트 `md5` | 내부 `.bin` CRC-32 | TB710FU 도너 적합성 |
| --- | --- | --- | ---: | ---: | --- | --- | --- |
| **`mica`** (`mica-user`) | **Dell XPS Googlebook** | **ARM64 / Qualcomm Snapdragon X (`bluey`)** | **7,810,682,625 B** (7.274 GiB) | **19,230,966,272 B** (17.910 GiB) | `5d46d2e3890ce0faf7308994de42f397` | `7287a676` | **1순위 (기존 포트 도너)** |
| **`quartz`** (`quartz-user`) | **HP Googlebook 14** | **ARM64 / Qualcomm Snapdragon X (`bluey`)** | 7,877,351,464 B (7.336 GiB) | 19,230,966,272 B (17.910 GiB) | `5b391382818ce3e8c6af78c1d057e26f` | `bfb26760` | 보조 ARM64 Qualcomm 후보 (동일 38파티션 GPT) |
| `moonstone` (`moonstone-user`) | Acer Googlebook 14 | x86_64 / Intel (`fatcat`) | 7,805,970,225 B (7.270 GiB) | 19,069,493,760 B (17.760 GiB) | `ef43ae4e7c1b13526cf8e91e4a8ea855` | `036ec4fa` | 부적합 (x86_64, `EFI-SYSTEM`) |
| `lapis` (`lapis-user`) | ASUS Googlebook 14 | x86_64 / Intel (`fatcat`) | 7,802,908,348 B (7.267 GiB) | 19,069,493,760 B (17.760 GiB) | `8f2d50e28ef5f5dbd7c2d582042c9b5a` | `ba1bff9f` | 부적합 (x86_64) |
| `ruby` (`ruby-user`) | Lenovo Googlebook 15 | x86_64 / Intel (`fatcat`) | 7,890,521,809 B (7.349 GiB) | 19,069,493,760 B (17.760 GiB) | `61d3b3db988cb4bf39359ca0492b4bf5` | `f01906ab` | 부적합 (x86_64) |
| *(참고) `mica` `276.R2`* (`16560795`) | Dell XPS Googlebook (이전 베이스라인) | ARM64 / Qualcomm Snapdragon X (`bluey`) | 7,601,781,259 B (7.080 GiB) | 19,230,966,272 B (17.910 GiB) | *(구 매니페스트 미보관)* | `4bbd8bfd` | 이전 기준선 (`Last-Modified: 2026-10-22`, HTTP 200 유지) |

**직접 다운로드 URL 목록 (모두 HTTP 200 실측 완료)**:
- `mica` `301.R2` (최신): `https://dl.google.com/device/recovery/mica-user/17068098/recovery.zip`
- `quartz` `301.R2` (최신 ARM64 보조): `https://dl.google.com/device/recovery/quartz-user/17068098/recovery.zip`
- `moonstone` `301.R2`: `https://dl.google.com/device/recovery/moonstone-user/17068098/recovery.zip`
- `lapis` `301.R2`: `https://dl.google.com/device/recovery/lapis-user/17068098/recovery.zip`
- `ruby` `301.R2`: `https://dl.google.com/device/recovery/ruby-user/17068098/recovery.zip`
- `mica` `276.R2` (이전 베이스라인 비교용): `https://dl.google.com/device/recovery/mica-user/16560795/recovery.zip`
- `quartz` `276.R2`: `https://dl.google.com/device/recovery/quartz-user/16560795/recovery.zip`

> **해시 메타데이터 주의사항**: 공식 `production_recovery.json`은 `md5`만 제공하며 `sha1` / `sha256` 필드는 포함하지 않습니다(또한 `zipfilesize` 필드는 모든 항목에서 플레이스홀더 값 `1`로 기재됨). `md5` 값이 `.zip` 전체 해시인지 압축 해제된 `android-desktop_signed_recovery_image.bin` 해시인지는 ChromeOS 구 `recovery2.json` 관례와 다를 수 있으므로, 전체 다운로드 후 로컬에서 `.zip`과 `.bin` 양쪽의 `md5` 및 `sha256`을 계산해 확정하고 `donors/mica.toml`에 `sha256`·`raw_sha256`을 고정해야 합니다.

---

## 2. `curl -fsSI` 접근성 및 HTTP 헤더 검증

2026-12-25T10:12:17Z 실행한 `curl -fsSI` 실측 결과:

### 2.1 `mica` `17068098` (`17.CL3B.260622.301.R2`) — 리베이스 대상

```text
$ curl -fsSI "https://dl.google.com/device/recovery/mica-user/17068098/recovery.zip"
HTTP/2 200
accept-ranges: bytes
cache-control: no-transform
cache-control: public
cache-control: max-age=86400
content-disposition: attachment
content-length: 7810682625
content-type: application/zip
etag: "748f933"
last-modified: Mon, 07 Dec 2026 16:54:17 GMT
server: downloads
x-identity-content-length: 7810682625
```

### 2.2 `mica` `16560795` (`17.CL3B.260622.276.R2`) — 비교 대조군

```text
$ curl -fsSI "https://dl.google.com/device/recovery/mica-user/16560795/recovery.zip"
HTTP/2 200
accept-ranges: bytes
content-length: 7601781259
content-type: application/zip
etag: "700c80c"
last-modified: Thu, 22 Oct 2026 21:07:34 GMT
x-identity-content-length: 7601781259
```

- `accept-ranges: bytes`를 지원하므로 대용량 다운로드 시 `curl -C -` 이어받기 및 원격 헤더 검사가 가능합니다.

---

## 3. 아카이브 포맷 및 GPT 레이아웃 원격 검증 (무다운로드)

전체 7.27 GiB 파일을 저장소에 내려받지 않고, HTTP `Range` 요청으로 끝 64 KiB(ZIP64 EOCD + Central Directory)와 선두 256 KiB(Local File Header + Deflate 스트림 앞 128 KiB 압축 해제)만 메모리에서 검사했습니다.

### 3.1 ZIP64 중앙 디렉터리 검사 결과

| 항목 | `mica` `17068098` (`301.R2`) | `mica` `16560795` (`276.R2`) |
| --- | --- | --- |
| 컨테이너 형식 | **ZIP64** (단일 엔트리, `Deflate` method=8) | **ZIP64** (단일 엔트리, `Deflate` method=8) |
| 내부 파일명 | **`android-desktop_signed_recovery_image.bin`** | `android-desktop_signed_recovery_image.bin` |
| 압축 크기 | `7,810,682,325` B | `7,601,780,959` B |
| 압축 해제 크기 | **`19,230,966,272` B** (`17.910 GiB`) | `19,230,966,272` B (`17.910 GiB`) |
| 멤버 CRC-32 | `7287a676` | `4bbd8bfd` |
| 멤버 `mtime` | `2026-11-30 12:05:42` | `2026-10-09 13:23:50` |
| 내부 이미지 유형 | **ChromeOS/Android 하이브리드 GPT Raw 디스크 이미지** (Android OTA `payload.bin` 아님) | 동일 |

- 내부 멤버명 `android-desktop_signed_recovery_image.bin`이 현 저장소의 [`donors/mica.toml`](../donors/mica.toml) (`recovery_member = "android-desktop_signed_recovery_image.bin"`) 및 [`patches/mica-inspection.toml`](../patches/mica-inspection.toml)과 **정확히 일치**합니다.

### 3.2 내부 GPT 파티션 테이블 비교 (`301.R2` vs `276.R2`)

- **섹터 크기**: 512 B, MBR 시그니처 `0x55aa`, GPT 헤더 `EFI PART` (LBA 1), 총 128 슬롯 중 **38개 활성 파티션**, `last_lba = 37560447` (`17.910 GiB`).
- **`301.R2` (`17068098`)와 `276.R2` (`16560795`)의 38개 GPT 파티션 이름 및 LBA 시작·끝 경계가 완전히 동일**합니다 (HP `quartz` `301.R2`도 동일한 38개 파티션 구조; 반면 Intel `moonstone`은 30개 파티션 + `EFI-SYSTEM` + `KERN-A 512 MiB`로 Qualcomm 전용 파티션 없음).

주요 추출 대상 파티션 (`mica` `17068098` 기준):

| 슬롯 | 파티션명 | LBA 범위 (512 B) | 크기 | 리베이스 시 용도 |
| ---: | --- | --- | ---: | --- |
| 2 | **`super`** | `344064..25509887` | **12,288.00 MiB (12 GiB)** | Android 동적 파티션 컨테이너 (`system`, `system_ext`, `product` 등 핵심 유저스페이스 추출원) |
| 6 / 7 | `vbmeta_a` / `vbmeta_b` | `25509888..25526271` | 각 4.00 MiB | 도너 AVB 디스크립터·롤백 메타 참조 |
| 8 / 9 | `init_boot_a` / `init_boot_b` | `25526272..25559039` | 각 8.00 MiB | 도너 `init` / 램디스크 diff 참조 |
| 10 / 11 | `vendor_boot_a` / `vendor_boot_b` | `25559040..25690111` | 각 32.00 MiB | 도너 부트 구성 참조 |
| 12 / 13 | `boot_a` / `boot_b` | `25690112..25952255` | 각 64.00 MiB | 도너 커널 설정/버전 참조 |
| 14 / 15 | `pvmfw_a` / `pvmfw_b` | `25952256..25968639` | 각 4.00 MiB | AVF / Protected VM 펌웨어 참조 |
| 16–19 | `dtb_a/b`, `dtbo_a/b` | `25968640..26009599` | 2 MiB / 8 MiB | Qualcomm 디바이스 트리 (TB710FU는 Lenovo stock 사용) |
| 27–34 | `modem_a/b`, `bluetooth_a/b`, `dsp_a/b`, `keymaster_a/b` | `26382336..28200959` | 350 / 8 / 75 / 10 MiB | Qualcomm 전용 펌웨어 (TB710FU는 Lenovo stock 유지) |
| 0 | `userdata` | `28790784..37298127` | 4,153.98 MiB | 초기 데이터 영역 |
| 37 / 38 | `ota_recovery_a` / `ota_recovery_b` | `4096..266239` 등 | 각 128.00 MiB | 복구 OTA 영역 |

---

## 4. 업스트림 `bangprovn/googlebookos-tb710fu` 저장소 현황 점검

2026-12-25 기준 GitHub API 조회 결과:

| 항목 | 업스트림 현황 (`bangprovn/googlebookos-tb710fu`) | 우리 포크 대비 차이 |
| --- | --- | --- |
| 기본 브랜치 (`main`) | HEAD **`6687cbff`** (`2026-11-14T07:54:09Z`, `"Update website link to gbos.bangprovn.com"`) | 로컬 `main` (`6687cbf`)과 **동일 (신규 커밋 0건)** |
| 기타 브랜치 | `gh-pages` (`45c8c84f`, `2026-11-20T16:05:32Z`) | `gbos.bangprovn.com` 쇼케이스 웹페이지 전용 (코드/도구 변경 없음) |
| 릴리스 | `alpha1-r2-device` 1건 (`2026-10-26T02:11:01Z`, `CL3B.260622.276.R2`) | 신규 릴리스 없음 |
| PR / 이슈 | PR `#1` 1건 (`TB710FU -> TB311FU / Helio G85` 리네임, `2026-11-25` 미병합 종료) | 관련 작업 없음 |
| 작성자 최근 활동 | `bangprovn/UniXNU-tb710fu` (`2026-12-21` push) | `301.R2` 리베이스 커밋 및 도너 자동화 도구 부재 |

따라서 **`301.R2` (`17068098`) 리베이스는 우리 포크에서 독자적으로 수행**해야 합니다.

---

## 5. 다음 단계: 안전한 다운로드 및 로컬 검증 절차

대용량 이미지(압축 7.3 GiB, 해제 17.9 GiB, 총 여유 공간 30 GiB 이상 권장)는 **git 저장소 외부 디렉터리**(예: `../artifacts/inputs/`)에 내려받아야 합니다.

```bash
# 1. 저장소 외부 작업 디렉터리 생성 및 이어받기 다운로드
mkdir -p ../artifacts/inputs
curl -fL -C - \
  -o ../artifacts/inputs/mica-17068098-301.R2-recovery.zip \
  "https://dl.google.com/device/recovery/mica-user/17068098/recovery.zip"

# 2. 크기(7810682625 B) 및 해시 검증 (ZIP MD5/SHA256)
stat -f%z ../artifacts/inputs/mica-17068098-301.R2-recovery.zip
md5 ../artifacts/inputs/mica-17068098-301.R2-recovery.zip
shasum -a 256 ../artifacts/inputs/mica-17068098-301.R2-recovery.zip

# 3. 원시 GPT 이미지 추출 시 (.bin 크기 19230966272 B 및 MD5 5d46d2e3890ce0faf7308994de42f397 대조)
unzip -p ../artifacts/inputs/mica-17068098-301.R2-recovery.zip \
  android-desktop_signed_recovery_image.bin \
  > ../artifacts/inputs/mica-17068098-301.R2.raw
md5 ../artifacts/inputs/mica-17068098-301.R2.raw
shasum -a 256 ../artifacts/inputs/mica-17068098-301.R2.raw

# 4. 기존 Rust 툴체인으로 도너 메타데이터 및 super 내부 동적 파티션 점검
target/release/gb donor inspect \
  ../artifacts/inputs/mica-17068098-301.R2-recovery.zip \
  --out ../artifacts/mica-301.R2.json
```

### Phase 3-B 리베이스 시 사전 점검 체크리스트

1. **해시 핀 업데이트**: 로컬 검증 완료 후 `donors/mica.toml`(또는 신규 `donors/mica-301r2.toml`)에 `301.R2`의 `sha256` / `raw_sha256` 반영.
2. **`super` 내부 논리 파티션 diff (`276.R2` vs `301.R2`)**: `system`, `system_ext`, `product`의 크기·파일시스템(ext4/erofs)·`build.prop`(예: `ro.build.version.incremental=17068098`, `ro.build.id=CL3B.260622.301.R2`) 및 신규 **Apps Lab** 관련 APK/APEX/VM 설정 변화 확인.
3. **기존 패치 호환성 재검증**:
   - `libvirglrenderer.so` 및 `crosvm` 4 GiB 패치(`patches/tb710fu/terminal/`, AVF `avf-display-mica-v17` AIDL/인터페이스 변경 여부).
   - `patches/donors/mica/terminal-websocket-onmessage-registration.patch` 대상 Terminal APK 해시 변화 여부.
   - `scripts/pack-custom-r2.sh` 및 주변기기 오버레이(`patches/tb710fu/peripherals/`) 호환성.
