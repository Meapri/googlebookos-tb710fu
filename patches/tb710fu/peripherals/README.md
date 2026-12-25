# TB710FU ROW 주변기기 검토용 초안

대상은 `googlebookos-tb710fu-alpha1-r2-device-20261021`과 `TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327`이다. [이미지 대조 보고서](../../../docs/r2-vs-stock-image-audit.md)에 원본 경로, 분석 방법, 첫날 실험 순서를 적었다.

**자동 적용하지 않는다.** 이 디렉터리는 설치기나 빌드에 연결하지 않았다. 태블릿이 도착하면 ROW와 수정하지 않은 R2를 같은 조건으로 먼저 측정한다. 특정 실패가 재현될 때만 한 번에 한 변수를 바꾼다. 원본 이미지, APK, 펌웨어, 서명 자료는 포함하지 않는다.

## 무엇을 언제 시험할까

| 확인한 차이 | 후보 파일 | 먼저 확인할 조건 |
| --- | --- | --- |
| `17ef:6271` 전용 IDC와 KL이 R2에서 빠짐 | [키보드 IDC](input/Vendor_17ef_Product_6271.idc), [세 키 조각](input/keyboard.kl.inc) | 키보드·터치패드가 같은 VID/PID를 광고한다. 두 노드의 이름·실제 분류·사용량 코드와 일반 키 동작을 따로 기록한다. |
| `17ef:61a1` 전용 파일과 ZUI 버튼 처리가 빠짐 | [펜 IDC](input/Vendor_17ef_Product_61a1.idc), [클릭 조각](input/pen-click.kl.inc) | 이 ID에서 좌표가 나올 때만 IDC를 검토한다. 버튼만 보고하는 블루투스 노드라면 IDC를 제외한다. 클릭 맵은 `MSC_SCAN 0x0c0614`를 확인한 다음 별도로 시험한다. |
| R2 제품 설정이 A2DP 우선순위를 `-1`로 지정 | [a2dp.patch](bluetooth/a2dp.patch) | AAC 등 지원이 확인된 동일 수신기로 기본 SBC 연결과 음성 통화를 먼저 시험한다. AAC·aptX·aptX HD·LDAC만 앱 기본값으로 되돌린다. Opus·LHDCv5는 유지한다. |
| 제품 LE 프로필 8개가 vendor 값과 충돌 | [le-profiles.patch](bluetooth/le-profiles.patch) | 실제 속성도 꺼져 있고 LE Audio 전용 수신기로 재현될 때. 설정 화면 표시, 기본 연결, 오프로드는 별도다. |
| LE 오프로드 값 2개가 `system_ext`와 충돌 | [le-offload.patch](bluetooth/le-offload.patch) | 프로필과 소프트웨어 경로를 먼저 검증한다. `persist.*`에 이미 저장된 값이 남을 수 있다. |
| 제품에 Intel 전용이라고 주석 처리한 HCI 명령 번호가 있음 | [scan-offload.patch](bluetooth/scan-offload.patch) | 실제 HCI 진단에서 `0xfc1e`와 스캔 실패가 연결될 때만 검토한다. R2 조사 범위에서는 `use_msft_hci_ext`를 읽는 코드를 확인하지 못했다. |
| R2 앱이 절전 진입 시 네 속성을 읽음 | [ACL](bluetooth/sleep-disconnect-acl.patch), [검색 모드](bluetooth/sleep-scan-mode-none.patch), [LE 스캔](bluetooth/sleep-stop-le-scan.patch), [광고](bluetooth/sleep-pause-advertisement.patch) | 각각 하나만 바꾼다. 연결 유지·재탐색·전력·외부 노출 시간을 함께 비교한다. 화면만 끄고 절전에 진입하지 않은 경우는 분리한다. |
| ROW에만 CDS 절전 예외가 있음 | [ambient-idle.xml](phone-link/ambient-idle.xml) → `/product/etc/sysconfig/ambient-idle.xml` | 실제 실행 버전과 사용자를 확인하고, 화면을 켜면 정상이며 유휴 상태에서만 문제가 재현될 때. 배터리 사용이 늘 수 있다. |
| 6개 기본 DTB의 `region_country`가 순정 ROW와 다름 | [region-country.dtsi](row/region-country.dtsi) | 해당 하드웨어의 순정 값이 ROW이고, 실제 부팅 트리의 차이를 읽는 코드와 증상이 연결될 때만 소스에 포함한다. 런타임 지역이나 인증 상태를 추정하지 않는다. |

## 입력 파일을 만드는 방법

`render.py`는 Python 표준 라이브러리로 원본 SHA-256, 중복 usage, 허용한 라벨을 검사하고 표준 출력으로 파일 하나를 쓴다. 저장소 루트에서 `R2_ROOT`와 `ROW_ROOT`를 각각 `system/usr` 등이 보이는 로컬 추출 루트로 설정한다. 아래 명령은 결과의 해시만 출력한다.

```sh
P=patches/tb710fu/peripherals
python3 "$P/render.py" keyboard "$R2_ROOT/system/usr/keylayout/Generic.kl" | shasum -a 256
python3 "$P/render.py" pen-click "$R2_ROOT/system/usr/keylayout/Generic.kl" | shasum -a 256
python3 "$P/render.py" keyboard-xml "$ROW_ROOT/system/usr/kb-type-config/lenovo_keyboard.xml" | shasum -a 256
python3 "$P/render.py" pen-xml "$ROW_ROOT/system/etc/pen/pen_config.xml" | shasum -a 256
```

| 모드 | 별도 실험 트리의 후보 경로 또는 용도 | 검증한 출력 SHA-256 |
| --- | --- | --- |
| `keyboard` | `/system/usr/keylayout/Vendor_17ef_Product_6271.kl` | `675ef13803f7f908873737b3aa1a4d9d7c410359b26ea6f17b08b084b915df8a` |
| `pen-click` | `/system/usr/keylayout/Vendor_17ef_Product_61a1.kl` | `549d2ab2a53c8195854d2297cf85e9ce13ee76c7303b8bf698d0a400e73b3ab0` |
| `keyboard-xml` | ROW 설정을 원본 그대로 로컬에서 검토 | `e21473aaee3b2336101430ff5486ccbdcbbf11c480824b1c75c3e9b6995a9515` |
| `pen-xml` | ROW 설정을 원본 그대로 로컬에서 검토 | `b0735497ee2d99b92f552ee36505f5579e4b261b53ef582bf993dad8f42143d5` |

- `.kl.inc`는 단독 배치하지 않는다. R2의 전체 `Generic.kl`을 기기별 파일 안에 보존한다. 공용 `Generic.kl`은 수정하지 않는다. 잠금·마이크 음소거·전체 화면은 R2 표준 키에 대응시킨 후보이며 원래 ZUI 동작과의 동등성은 미확인이다. 펜의 `STYLUS_BUTTON_PRIMARY`는 이벤트 전달 실험용이다.
- IDC의 후보 위치는 같은 이름의 `/system/usr/idc/`다. ROW의 `61A1` 표기를 R2의 `%04x` 형식에 맞춰 소문자로 바꿨다. 키보드 두 노드에 터치패드 타입을 강제하지 않는다. 두 XML을 읽는 서비스가 이식되기 전에는 XML을 설치하지 않는다.
- 키보드와 펜 모두 `dumpsys input`에서 선택된 파일을 확인하고, 원래 일반 키·단축키·필기·절전 복귀 중 하나라도 퇴행하면 해당 기기별 파일을 제외한 기준 빌드로 돌아간다.

## 순정 전용 파일 32개를 각각 검토하기

`row-diff`는 [보류·대체 목록](evidence/held.tsv)의 원래 파일명과 [원본 SHA-256](evidence/files.tsv)이 모두 맞을 때만 해당 파일 하나의 unified diff를 표준 출력으로 만든다. 목적지는 `review-only/ROW/...`로 고정했다. 검토자가 로컬에 가진 ROW에서 전용 IDC·KL·XML과 Bluetooth 설정을 대조할 수 있다. 출력 자체는 설치 대상에서 제외한다. Python 3.9 이상이 필요하다.

```sh
python3 "$P/render.py" row-diff "$ROW_ROOT/system/usr/idc/Vendor_17ef_Product_6271.idc"
python3 "$P/render.py" row-diff "$ROW_ROOT/system/etc/pen/pen_config.xml"
```

실제 32개 파일로 생성·적용·바이트 대조·역적용을 확인했다. 이 중 끝에 줄바꿈이 없는 원본 두 개도 보존했다. 잘못된 입력 6개는 모두 출력 없이 거부했다. `replacement`는 앞의 소규모 대체 후보를, `lab-only`는 조건부 실험을, `hold`는 다른 SKU·원래 앱·다른 스택 버전 등의 확인이 필요함을 뜻한다.

## 재현과 검토 한계

- `bluetooth/*.patch`의 기준은 [파일 표](evidence/files.tsv)에 있는 R2 `/product/etc/build.prop`이다. `product/`가 보이는 원본 복사의 루트에서 `git apply --no-index --check /절대경로/a2dp.patch`처럼 검사한다. 여덟 개를 각각 실제 바이트에 적용하고 역적용한 뒤 원본과 비교했다. 인접한 문맥이 겹치므로 일괄 적용을 전제로 하지 않는다.
- [보류한 속성](row/held-properties.prop.draft)은 원본 줄 번호와 조건만 담은 주석이다. [보류·대체 목록](evidence/held.tsv)은 ROW 입력 파일 24개, 키보드 XML, 펜 관련 XML 5개, BT 모듈 설정 2개를 추적한다. 신규 하드웨어 ID, 다른 Bluetooth 모듈 버전, 독점 앱용 권한을 일괄 이식하지 않는다.
- `zui/`는 소스 검토 전용이다. [서비스 이름](zui/service_contexts.draft)과 [서비스 타입](zui/services.cil.draft)은 `system_ext_service_contexts` 및 `system_ext_sepolicy.cil`에 대응한다. R2 `plat_sepolicy.cil:71491`에서 `system_server_service`에 등록·검색을 허용한다. 배터리 서비스는 소유자 확인 전까지 이 그룹에서 빼고 검색만 제안했다. [펜 속성 라벨](zui/property_contexts.draft)과 [파일 읽기](zui/pen-property.cil.draft)는 별도 쌍이다. 실제 서버와 클라이언트가 없는 상태에서는 어느 쌍도 배포하지 않는다. 앱 권한과 속성 쓰기를 추가하지 않았다.
- Debian `secilc`로 재구성한 정책은 ROW와 R2 모두 `neverallow` 검사에 실패했다. R2는 CIL 두 파일 추가 전후 오류 로그가 동일했다. 플랫폼 빌드의 정책·컨텍스트 검사와 실제 enforcing 검증이 남았다. 이 결과로 SELinux를 완화할 근거는 없다.
- 원본 이미지 비교에 [이미지 표](evidence/images.tsv), [속성별 파일과 줄 번호](evidence/properties.tsv), [Bluetooth 문자열 위치](evidence/bt-consumers.tsv), [CDS 권한 표](evidence/phone-link.tsv)를 사용한다. `-`는 해당 비교 입력이나 해당 열의 항목이 없다는 뜻이다. R2가 배포하지 않는 파티션은 태블릿에서 따로 확인해야 한다.
