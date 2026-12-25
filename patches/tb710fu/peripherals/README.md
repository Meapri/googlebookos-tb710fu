# TB710FU ROW 주변기기 검토용 초안

대상은 `googlebookos-tb710fu-alpha1-r2-device-20261021`과 `TB710FU_ROW_OPEN_USER_Q00019.0_A16_ZUI_17.5.04.059_ST_260327`이다. [이미지 대조 보고서](../../../docs/r2-vs-stock-image-audit.md)에 원본 경로와 분석 방법을, [키보드·펜 확인법](../../../docs/keyboard-pen-tuning.md)에 정발 12GB 기기 `17.5.04.025_251127_ROW`의 실측값과 R2 시험 절차를 적었다.

**순정과 수정하지 않은 R2를 같은 조건으로 먼저 측정한다.** 아래 렌더러는 후보 파일을 하나씩 만든다. [패키징 스크립트](../../../scripts/pack-custom-r2.sh)의 `--with-peripherals`는 기본 키보드 KL, 포고 공용 IDC, BLE 클릭 KL을 함께 넣는 별도 옵션이다. 각 파일의 효과는 개별 시험으로 확인한다. 원본 이미지, APK, 펌웨어, 서명 자료는 포함하지 않는다.

## 무엇을 언제 시험할까

| 확인한 차이 | 후보 파일 | 먼저 확인할 조건 |
| --- | --- | --- |
| 포고 키보드와 터치패드가 `17ef:6271` 공유 | [키보드 조각](input/keyboard.kl.inc), [선택적 IDC](input/Vendor_17ef_Product_6271.idc) | 일반 키·탭·제스처는 R2 기본값부터 시험한다. 특수 키를 보완하는 KL과 두 노드의 외장 정책을 바꾸는 IDC는 별개다. |
| 필기와 BLE 버튼이 별도 노드 | [클릭 조각](input/pen-click.kl.inc) | `17ef:61a1`에서 `MSC_SCAN 0x0c0614`와 키 이벤트가 짝을 이룰 때만 시험한다. BLE와 `NVTCapacitivePen` 어느 쪽에도 IDC를 설치하지 않는다. |
| R2 제품 설정이 A2DP 우선순위를 `-1`로 지정 | [a2dp.patch](bluetooth/a2dp.patch) | AAC 등 지원이 확인된 동일 수신기로 기본 SBC 연결과 음성 통화를 먼저 시험한다. AAC·aptX·aptX HD·LDAC만 앱 기본값으로 되돌린다. Opus·LHDCv5는 유지한다. |
| 제품 LE 프로필 8개가 vendor 값과 충돌 | [le-profiles.patch](bluetooth/le-profiles.patch) | 실제 속성도 꺼져 있고 LE Audio 전용 수신기로 재현될 때. 설정 화면 표시, 기본 연결, 오프로드는 별도다. |
| LE 오프로드 값 2개가 `system_ext`와 충돌 | [le-offload.patch](bluetooth/le-offload.patch) | 프로필과 소프트웨어 경로를 먼저 검증한다. `persist.*`에 이미 저장된 값이 남을 수 있다. |
| 제품에 Intel 전용이라고 주석 처리한 HCI 명령 번호가 있음 | [scan-offload.patch](bluetooth/scan-offload.patch) | 실제 HCI 진단에서 `0xfc1e`와 스캔 실패가 연결될 때만 검토한다. R2 조사 범위에서는 `use_msft_hci_ext`를 읽는 코드를 확인하지 못했다. |
| R2 앱이 절전 진입 시 네 속성을 읽음 | [ACL](bluetooth/sleep-disconnect-acl.patch), [검색 모드](bluetooth/sleep-scan-mode-none.patch), [LE 스캔](bluetooth/sleep-stop-le-scan.patch), [광고](bluetooth/sleep-pause-advertisement.patch) | 각각 하나만 바꾼다. 연결 유지·재탐색·전력·외부 노출 시간을 함께 비교한다. 화면만 끄고 절전에 진입하지 않은 경우는 분리한다. |
| ROW에만 CDS 절전 예외가 있음 | [ambient-idle.xml](phone-link/ambient-idle.xml) → `/product/etc/sysconfig/ambient-idle.xml` | 실제 실행 버전과 사용자를 확인하고, 화면을 켜면 정상이며 유휴 상태에서만 문제가 재현될 때. 배터리 사용이 늘 수 있다. |
| 6개 기본 DTB의 `region_country`가 순정 ROW와 다름 | [region-country.dtsi](row/region-country.dtsi) | 해당 하드웨어의 순정 값이 ROW이고, 실제 부팅 트리의 차이를 읽는 코드와 증상이 연결될 때만 소스에 포함한다. 런타임 지역이나 인증 상태를 추정하지 않는다. |

## 입력 파일을 만드는 방법

`render.py`는 Python 3.9 이상과 표준 라이브러리만 사용한다. `R2_ROOT`와 `ROW_ROOT`는 각각 `system/usr`가 보이는 로컬 추출 루트, `OUT`은 새 시험용 디렉터리다. `--out-dir`을 주면 지정된 상대 경로에 파일 하나를 `0644`로 만들고 바이트와 권한을 재검사한다. 기존 파일을 덮어쓰지 않는다. 생략하면 기존처럼 원문을 표준 출력으로 내보낸다.

```sh
P=patches/tb710fu/peripherals
OUT="$(mktemp -d)"
G="$R2_ROOT/system/usr/keylayout/Generic.kl"
python3 "$P/render.py" --verify
python3 "$P/render.py" --verify "$G"

# 아래는 서로 다른 시험 트리다. 필요한 후보만 고른다.
python3 "$P/render.py" keyboard "$G" --out-dir "$OUT/keyboard"
python3 "$P/render.py" keyboard --hangul "$G" --out-dir "$OUT/keyboard-ko"
python3 "$P/render.py" pen-click "$G" --out-dir "$OUT/pen"
python3 "$P/render.py" pogo-idc --out-dir "$OUT/external"

# ROW XML은 원문 대조용이다.
python3 "$P/render.py" keyboard-xml "$ROW_ROOT/system/usr/kb-type-config/lenovo_keyboard.xml" | shasum -a 256
python3 "$P/render.py" pen-xml "$ROW_ROOT/system/etc/pen/pen_config.xml" | shasum -a 256
```

| 모드 | 별도 실험 트리의 후보 경로 또는 용도 | 검증한 출력 SHA-256 |
| --- | --- | --- |
| `keyboard` | `/system/usr/keylayout/Vendor_17ef_Product_6271.kl` | `10fbbed0b1c59519ade4ac07effa623abd45ca1c7d5f293be0576e26e1010e2d` |
| `keyboard --hangul` | 같은 경로, 122를 `LANGUAGE_SWITCH`로 교체 | `8211ae48b55f814291e7b34e2f83158e9097aacd62f7b3d1420145ed14886371` |
| `pen-click` | `/system/usr/keylayout/Vendor_17ef_Product_61a1.kl` | `4adf41aebcda99c53b85f6a963ab9897079b57447a435b4fe4db3404400c224b` |
| `pogo-idc` | `/system/usr/idc/Vendor_17ef_Product_6271.idc` | `95039c6b63ea7423598179c76f7a4580a90ba007a420786005fe9d367efb5efa` |
| `keyboard-xml` | ROW 설정을 원본 그대로 로컬에서 검토 | `e21473aaee3b2336101430ff5486ccbdcbbf11c480824b1c75c3e9b6995a9515` |
| `pen-xml` | ROW 설정을 원본 그대로 로컬에서 검토 | `b0735497ee2d99b92f552ee36505f5579e4b261b53ef582bf993dad8f42143d5` |

`--verify`는 내장 시험 데이터로 두 KL·한영 변형·IDC의 생성과 오류 거부를 검사한다. `--verify "$G"`는 [해시가 일치하는 R2 전체 원본](evidence/files.tsv)으로 같은 검사를 한다. 기기별 KL을 출력하려면 원본 `Generic.kl`이 필요하다. 검증 범위는 이 R2의 선언 문법과 검토한 변경뿐이다. 중복 스캔 코드와 HID usage를 분리해 검사하고 모든 라벨·플래그·축·LED·센서 선언을 결과와 대조한다. 공용 `Generic.kl`과 KCM은 수정하지 않는다. `.kl.inc` 조각과 ROW XML은 단독 설치하지 않는다.

### R2에서 확인한 근거

- **키보드** — `vendor_boot.img`의 `lenovo_keyboard.ko`에서 `hid_to_sc`(`.rodata+0x310`)의 HID `0x90`은 Linux 122(`KEY_HANGEUL`)다. ROW 6271과 R2 Generic의 144행은 모두 `KANA`다. 실물 한·영 키가 122를 보낼 때만 `--hangul`을 쓴다. `custom_key_map`(`+0x410`)과 ROW 6271 KL 448–455행이 뒷받침하는 잠금·마이크 음소거·전체 화면만 추가한다. 이 모델에서 용도가 확인되지 않은 `0x0c0390`·`0x0c0393`은 비워 둔다.
- **보류한 키** — ROW XML에서 패드 전환 지원은 꺼져 있다. `TP_MUTE`, `SPLIT_SCREEN`, `SUPER_CONNECT`, `APP1`·`APP2`와 펜의 길게 누르기·다중 클릭·슬라이드는 [순정 키별 대조표](../../../docs/r2-vs-stock-image-audit.md)에 남겼다. R2에 같은 동작을 제공하는 처리 경로가 확인되지 않아 임의의 앱이나 단축키를 배정하지 않았다.
- **터치패드** — R2 `libinput.so`의 파일 검색 함수(`0x100468`)와 [AOSP 검색 순서](https://android.googlesource.com/platform/frameworks/native/+/refs/heads/main/libs/input/InputDevice.cpp#66)를 대조했다. `libinputflinger.so`의 `EventHub::openDeviceLocked`(`0x1e6338`)와 `InputDevice::createMappers`(`0x201a3c`)가 [멀티터치·포인터 조건](https://android.googlesource.com/platform/frameworks/native/+/refs/heads/main/services/inputflinger/reader/EventHub.cpp#2397)에 따라 전용 매퍼를 선택한다. `device.internal`을 생략하면 버스 `0019`는 내장으로 분류된다. ROW `.059`가 쓴 `device.lenovo_type`과 다른 모델의 `gestureProp.*` 값은 옮기지 않는다.
- **타이핑 중 오탭** — `InputReader::notifyMouseCursorFadedOnTyping`(`0x20d250`)은 `isPreventingTouchpadTaps`가 읽는 상태를 켠다. `UncapturedGestureConverter`에 탭 재개·스크롤·핀치·다중 손가락 처리 경로가 있다. 오탭 억제와 손바닥 판별 성능은 분리해서 측정한다.
- **펜** — `nt36532_ts.ko`의 `nvt_haptics_store`(`0xa7e4`)가 `nvt_pen_max_pressure_reconfig`(`0x21d0`)를 호출한다. 인자 1이면 최대 8191, 그 외에는 4095로 입력 장치를 재등록하는 경로다. 실제 호출 여부는 미확인이다. [필압과 기울기 처리](https://android.googlesource.com/platform/frameworks/native/+/refs/heads/main/services/inputflinger/reader/mapper/TouchInputMapper.cpp#711)는 선언된 축에 맡긴다. ROW의 `Vendor_17ef_Product_61A1.idc`는 `touchScreen`을 지정한다. 좌표가 별도 노드에서 나오므로 R2용 소문자 `61a1` IDC도 만들지 않는다.
- **프레임워크** — R2 `services.jar!classes2.dex`의 `KeyGestureController`에 Meta·Alt+Tab·언어 전환·캡처 처리, `InputSettingsObserver`에 탭 클릭 설정 전달 경로가 있다. `classes3.dex`의 `PhoneWindowManager.interceptKeyBeforeQueueing`은 스타일러스 버튼 308–311을 소비하고 `stylus_buttons_enabled`가 켜져 있으면 상태 표시줄로 보낸다. BLE 클릭을 308로 변환해도 ZUI 메모·햅틱 동작은 보장되지 않는다.

별도 ARM64 컨테이너에서 R2의 `libinput.so`를 직접 로드해 `KeyLayoutMap`·`PropertyMap`으로 생성물 4개를 파싱했다. `mapKey` 결과와 `framework.jar!classes4.dex`의 `KeyEvent` 상수가 **952/952개** 일치했다(기본 318, 한영 318, 펜 316). 가상 파일 트리로 두 포고 노드의 IDC 공유, 버전 우선, 이름 대체, `0000:0000`의 이름 검색을 확인했다. 이 별도 검사는 `--verify`에 포함되지 않는다. 실제 키가 보내는 이벤트와 부팅 후 선택된 파일은 실기기에서 확인한다.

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
