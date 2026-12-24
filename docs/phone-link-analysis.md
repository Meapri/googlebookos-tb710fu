# TB710FU Phone Link 기기 탐색 실패: 원인 분석과 실기기 디버깅 플레이북

작성 기준일: 2026-12-25. 실기기 없이 저장소, AOSP 소스(`android16-qpr2-release`), 공개 문서만으로 작성했습니다.

## 1. 결론

1. **아직 원인은 확정되지 않았습니다.** 저장소에 남은 관측은 "상대 폰을 찾지 못한다"는 한 줄뿐이고([KNOWN_ISSUES](../releases/alpha1/KNOWN_ISSUES.md)), 폰 기종, OS 버전, 계정, GMS 버전, 로그는 기록되어 있지 않습니다.
2. **드라이버보다 전제 조건을 먼저 확인해야 합니다.** Google은 **Android 17 이상 폰**, 같은 Google 계정, 같은 Wi-Fi, 양쪽 Bluetooth/Wi-Fi 켜짐, 양쪽 크로스 디바이스 서비스 켜짐을 요구합니다. 정품 Googlebook도 출시 초기에 페어링 문제가 있었고, Play 서비스와 Cross-device services 업데이트로 고쳤습니다. 이 포트의 기반은 2026년 6월 빌드(`CL3B.260622`)입니다.
3. **기존 진단 도구는 새 태블릿에서 틀린 답을 냈습니다.** 개발용 태블릿의 사용자 11 / UID 1110128이 고정되어 있었습니다. 새 태블릿의 메인 사용자는 10일 가능성이 높은데, 이 경우 "주변 기기를 찾는 중" 알림이 실제로 떠 있어도 `notification_absent`로 보고했습니다. 이번에 수정했습니다(5절).
4. **도착 당일에는 6절의 0~3단계만 먼저 하면 됩니다.** 여기서 사용자, 버전/계정, 무선 중 어느 층의 문제인지 갈립니다.

### 근거 등급

| 표시 | 뜻 |
| --- | --- |
| **[저장소]** | 이 저장소의 코드나 문서에서 직접 확인 |
| **[AOSP]** | `android16-qpr2-release` 소스에서 확인. 기기의 시스템은 Android 17이므로 형식이 다를 수 있음 |
| **[공개]** | Google 도움말이나 언론 보도(8절) |
| **[추정]** | 위 근거에서 추론. 실기기 확인 필요 |

## 2. 탐색은 어떻게 동작하나

앱은 비공개 소스이므로 내부 프로토콜 전체를 단정할 수는 없습니다. 확인된 경계와 추정을 나눠 적습니다.

```text
[Android 17+ 폰]                                [TB710FU / Googlebook OS]
 Cross-device services: Apps 켜짐                 작업 표시줄 > 휴대전화 앱
        │                                                │
 Play 서비스 + 같은 Google 계정  ◄── 기기 그룹 ──►  Play 서비스(메인 사용자)
        │                                                │
 BLE 광고/스캔                  ◄── 근접 탐색 ──►  com.google.ambient.streaming
        │                                                │
 Wi-Fi(같은 AP, 로컬 네트워크)    ◄── 데이터 전송 ──►  앱 화면 스트리밍
                                                         │
                       Bluetooth/Wi-Fi 모듈 ─ VINTF/SELinux ─ Lenovo vendor HAL ─ 무선 칩
```

| 층 | 하는 일 | 근거 |
| --- | --- | --- |
| UI/서비스 | `com.google.ambient.streaming`(Cross-Device Services)의 `RemoteAppsLauncherActivity`. 알림 채널은 `device_link_channel_id`, 제목은 탐색 중/대기/연결됨 세 가지 | [저장소] |
| 기능 플래그 | `loadInitialFeatureStatus()`가 기능 상태를 받아옴. 꺼져 있으면 `MULTIDEVICE_SYNC is disabled` 로그 | [저장소] |
| 계정/그룹 | 같은 계정의 기기끼리 "기기 그룹"을 이룸. 그룹당 폰 2대까지 지원 | [공개] |
| 근접 탐색 | Play 서비스가 로컬 Wi-Fi와 BLE로 탐색, 인증, 연결을 처리한다고 보도됨 | [공개], 2차 출처 |
| 로컬 네트워크 | Android 17을 대상으로 하는 앱은 `ACCESS_LOCAL_NETWORK` 권한 없이는 mDNS/UDP/TCP 로컬 통신이 차단됨. UDP는 `EPERM`, TCP는 보통 타임아웃 | [공개] |
| 전송 | 같은 Wi-Fi AP 사용이 공식 요구사항. **Wi-Fi Direct 사용 여부는 확인되지 않음** | [공개] / [추정] |

### 이 포트에서 특히 다른 점

- **메인 사용자와 시스템 사용자가 다릅니다(HSUM).** 사용자 0은 사람이 쓰지 않는 시스템 사용자입니다. 도너 설정 `config_hsumBootStrategy=1`은 초기 설정을 마친 기기를 **부팅할 때 사용자 0으로** 보냅니다. [저장소] [AOSP]
- **Bluetooth는 활성 사용자의 호출만 받습니다.** Bluetooth 프로세스와 다른 사용자가 호출하면 `Not allowed for non-active user and non-system and non-managed user` 로그를 남기고 거부합니다. 단, HSUM의 사용자 0은 허용됩니다. [AOSP] 그래서 **사용자 0에서 스캔이 성공해도 메인 사용자에서 된다는 증거가 아닙니다.**
- **사용자를 전환하면 켜져 있던 Bluetooth가 재시작됩니다.** `am switch-user` 직후의 스캔 실패는 결함으로 보면 안 됩니다. [AOSP]
- **시스템은 Dell `mica`(Android 17), vendor는 Lenovo(Android 16)입니다.** `system`/`system_ext`/`product`만 도너 것이고 HAL과 커널 모듈은 Lenovo 것입니다. [저장소]
- **VINTF:** Bluetooth 모듈은 AIDL `IBluetoothHci`를 먼저 쓰고, 없으면 HIDL로 내려갑니다. 202504 프레임워크 매트릭스는 AIDL Bluetooth, Wi-Fi v2~3, supplicant v3~4를 나열합니다. [AOSP] Lenovo vendor가 실제로 무엇을 선언하는지는 저장소에 없습니다.
- **SELinux:** `patches/tb710fu/*.cil`에는 Bluetooth, Wi-Fi, GMS, 크로스 디바이스 관련 규칙이 **하나도 없습니다**. 변경은 crosvm, 터미널, QESDSYS 쪽뿐입니다. [저장소] 패치가 탐색을 직접 막는다는 증거는 없지만, 도너 정책과 Lenovo vendor 정책의 조합은 검증된 적이 없습니다.
- **Play 인증이 확인되지 않았습니다.** 기능 플래그나 계정 등록에 영향을 줄 수 있습니다. [저장소] / [추정]

## 3. 기존 진단이 보는 것과 놓치는 것

| 도구 | 알 수 있는 것 | 알 수 없는 것 |
| --- | --- | --- |
| `notification_state_v2` | 앱이 게시한 상태(탐색 중/대기/연결됨) | 실제 전파 송수신. **한국어 화면에서는 `unrecognized_title`** |
| `activity_headers_v2`, `activity_shape` | 화면이 떠 있는지, 소유 사용자 | 포커스, 탐색 진행 |
| `feature_log_counts_v2` | 기능 상태 로드, `MULTIDEVICE_SYNC` 꺼짐 로그 횟수 | 0회는 정상의 증거가 아님(로그가 밀려났을 수 있음) |
| `permission_grants_v2` | 9개 권한의 요청/허용 상태 | **`BLUETOOTH_ADVERTISE`, AppOps, 권한 그룹의 실제 효력** |
| `phone_link_ui_probe` | 영어 고정 문구 11개의 개수 | 상대 기기 이름, 원인. **한국어 화면에서는 모두 0** |
| `gb` 런타임 수집(`crates/gb-cli/src/runtime.rs`) | HSUM 여부, 메인/전면 사용자, 기능 목록, 서비스 목록, `lshal` | 사용자 불일치를 **판정하지는 않음**. 로그 필터에 Bluetooth/GMS가 없음 |
| `bluetooth_status` | 어댑터 켜짐/꺼짐 | 스캔과 광고 능력 |
| `bluetooth_le_scan` | 5초 저전력 수동 스캔의 콜백 수 | 아래 설명 참고 |

`bluetooth_le_scan`의 **0회를 "BLE 고장"으로 읽으면 안 됩니다.** 저전력 모드는 5초 중 일부 시간만 듣고, `neverForLocation`은 일부 비콘을 걸러냅니다. 반대로 콜백이 있으면 메인 사용자에서 BLE 수신이 된다는 강한 신호입니다.

**아무 도구도 보지 못하는 것:** GMS/앱 버전, 폰의 버전과 설정, 기기 그룹, BLE **광고**(태블릿이 보이는지), mDNS와 AP 격리, 로컬 네트워크 차단, SELinux 거부, 선언된 HAL과 실제 서비스의 비교, Bluetooth의 사용자 거부 로그. 6절의 수집 단계가 이 빈칸을 채웁니다.

## 4. 원인 가설 순위

순위는 사전 확률과 확인 비용을 함께 본 판단이며 측정값이 아닙니다.

| 순위 | 가설 | 왜 의심하나 | 맞다면 보이는 것 | 조치 |
| --- | --- | --- | --- | --- |
| **1** | 폰 또는 계정의 전제 조건 미충족 | Android 17 폰이 필수. 실패 당시 폰 정보가 기록되지 않음 | 폰이 Android 16 이하, 계정 불일치, `Apps` 꺼짐 | 6절 0단계 |
| **2** | GMS/Cross-device services가 오래됨 | 정품에서도 업데이트로 해결된 문제. 기반 빌드가 6월판 | 버전이 아래 기준 미만 | Play 스토어에서 **양쪽** 업데이트 후 둘 다 재부팅 |
| **3** | 잘못된 사용자에서 실행 중 | 부팅 전략 1은 사용자 0으로 부팅. 일부 EDL 리셋 후 수동 선택이 필요했음 | `owner_not_foreground` 또는 Bluetooth의 `Not allowed for non-active user` | `am switch-user`, 이후 `owner_boot_strategy` 예제 |
| **4** | 기능 플래그 꺼짐, 미인증, 기기 그룹 오염 | Play 인증 미확인. 초기화를 반복한 기기가 중복 등록되어 연결이 멈춘 사례가 있음 | `multidevice_sync_disabled` ≥ 1, 그룹에 같은 기기가 여러 개 | 중복 세션 로그아웃, 인증 상태 확인 |
| **5** | 메인 사용자의 권한 부족 | 런타임 권한은 사용자별. Android 17에서 로컬 네트워크 권한이 필수화 | `runtime_owner10_granted: false` | 설정에서 "근처 기기" 허용 |
| **6** | BLE 스캔/광고 실패 | 시스템 17 + vendor 16 조합에서 Bluetooth 종단 시험을 한 적이 없음 | 다른 BLE 앱에서도 실패, HCI 오류, HAL 재시작 | HAL/VINTF 확인. 7절 |
| **7** | 로컬 네트워크 경로 차단 | AP 격리, 게스트 Wi-Fi, VPN. HTTPS 시험 통과로는 알 수 없음 | 핫스팟으로 바꾸면 성공 | 네트워크 변경 |
| **8** | SELinux 거부 | 정책 조합 미검증 | 탐색 시각과 일치하는 `avc: denied` | 해당 거부만 최소 허용 |
| **9** | 도너의 Wi-Fi/Bluetooth 오버레이 불일치 | `product`가 Dell용 | 특정 기능만 미지원으로 표시 | 오버레이 비교 후 RRO |

버전 기준 [공개]:

| 구성 요소 | 최소(2026-10 안내) | 최신 확인값(2026-12-17) |
| --- | --- | --- |
| Google Play 서비스 | 26.37 | 26.43.30 |
| Cross-device services | 1.0.1346 | 1.0.1393.1036324617 |

## 5. 이번에 고친 것

| 문제 | 영향 | 수정 |
| --- | --- | --- |
| 사용자 11 / UID 1110128 고정(AWK 4개, 래퍼, Java 프로브, Rust 검사기) | 다른 태블릿에서 거짓 `notification_absent`, 또는 전부 거부 | 실제 소유자를 인자로 받음. 생략 시 기존 값 유지 |
| 권한 리듀서가 사용자 11만 허용 | 사용자 10의 권한을 읽을 수 없음 | 10~214 허용. 키 이름은 `runtime_owner10_granted`처럼 사용자를 따름 |
| 래퍼의 `activity`가 구형 리듀서에만 연결됨 | Android 16 형식(`uid=`, `displayId=` 포함)을 절대 해석하지 못함 | `activity-v2`, `activity-shape` 추가 |
| 로그/권한 리듀서에 실행 경로가 없음 | 수동 파이프라인 필요, NUL 처리 누락 위험 | `feature-log`, `permissions-streaming`, `permissions-gms` 추가 |
| HSUM 확인 없음 | 사용자 0에서 측정하고도 정상처럼 보임 | `owner` 모드 추가. `hardware_probe`는 HSUM의 사용자 0을 거부 |
| macOS에서 `Read` 미사용 경고 | 경고 2건 | Linux 전용 블록 안으로 이동 |

- `owner_user=""`처럼 **조회에 실패한 빈 값은 거부**합니다. 조용히 11로 바뀌지 않습니다.
- `feature-log`는 `--pid` 대신 `--uid`를 씁니다. 같은 앱이 여러 사용자로 실행될 수 있기 때문입니다. `logcat -t N --uid`는 **먼저 N줄을 자른 뒤** UID를 거르므로 쓰지 않았습니다. [AOSP]
- V1 리듀서 중 `notification_state`, `feature_log_counts_v1`, `permission_grants_v1`은 V2로 대체된 기록용이라 그대로 두었습니다. 뒤의 두 개는 NUL 문자를 빈 문자열로 만드는 AWK(V2 주석에 따르면 Android도 해당, macOS에서 재현)에서 정상 입력까지 거부하므로 실기기에서 쓰지 마세요.
- **소유 범위 밖이라 고치지 못한 것:** `crates/gb-tools/src/phone_link_setup.rs`의 `owner == 11`, `u11` 고정. 새 태블릿에서는 "시작하기" 버튼 도우미가 거부합니다. 같은 방식의 수정이 필요합니다.

## 6. 도착 당일 플레이북

모든 단계는 읽기 전용이며, 설정을 바꾸는 명령은 **[변경]** 으로 표시했습니다. 로그에는 계정명, 기기명, MAC 주소가 들어갈 수 있으니 **원본을 공개 저장소에 올리지 마세요.**

```sh
export S=<시리얼>
A() { adb -s "$S" shell "$@"; }
OUT=~/phone-link-$(date +%Y%m%d-%H%M); mkdir -m 700 "$OUT"
```

### 0단계: 전제 조건 (5분, 코드 불필요)

- [ ] 폰이 **Android 17 이상** (삼성은 One UI 9)
- [ ] 태블릿과 폰이 같은 개인 Google 계정
- [ ] 같은 Wi-Fi. 게스트망과 VPN은 끔
- [ ] 양쪽 Bluetooth, Wi-Fi 켜짐
- [ ] 폰: 설정 > 크로스 디바이스 서비스 > 활동 이어하기 > **앱** 켜짐
- [ ] 태블릿: 설정 > 연결된 기기 > 연결 환경설정 > 크로스 디바이스 서비스 켜짐
- [ ] 기기 그룹에 같은 태블릿이 여러 번 나오지 않음

가능하면 **정품 Googlebook이나 다른 Android 17 폰**으로 같은 계정을 한 번 시험하세요. 폰/계정 문제와 태블릿 문제를 가장 빨리 가릅니다.

### 1단계: 올바른 사용자인지 확인

```sh
A mkdir -p /data/local/tmp/gb-pl
adb -s "$S" push scripts/lib/phone_link_* /data/local/tmp/gb-pl/
D=/data/local/tmp/gb-pl
A sh $D/phone_link_scalar_capture.sh owner | tee "$OUT/owner.json"
```

| `status` | 뜻 | 다음 행동 |
| --- | --- | --- |
| `owner_resolved` | 정상 | `main_user`, `target_uid`를 적고 2단계로 |
| `owner_not_foreground` | 사용자 0 등 다른 사용자가 앞에 있음(**가설 3**) | **[변경]** `A am switch-user <main_user>` 후 잠금 해제, 30초 대기 |
| `owner_locked` | 잠금 해제 전 | 화면 잠금 해제 |
| `target_uid_unresolved` | 메인 사용자에 앱이 없음 | `A pm list packages -U --user <main_user>`로 확인 |
| `headless_mode_unconfirmed` | HSUM이 아니거나 속성을 읽지 못함 | `A getprop ro.fw.mu.headless_system_user` 확인 |
| `main_user_unresolved` | 메인 사용자가 지정되지 않음 | `A cmd user list -v` 확인, 초기 설정 완료 여부 확인 |

```sh
U=<main_user>; UIDT=<target_uid>
```

### 2단계: 버전과 정체성

```sh
for p in com.google.android.gms com.google.ambient.streaming; do
  echo "== $p"; A dumpsys package $p | grep -E '^ +(versionName|targetSdk|versionCode)' | sort -u
done | tee "$OUT/versions.txt"
A getprop ro.build.fingerprint; A getprop ro.vendor.build.fingerprint
A pm path --user $U com.google.ambient.streaming
```

- 4절 기준 미만이면 **여기서 멈추고** Play 스토어에서 양쪽을 업데이트한 뒤 둘 다 재부팅해 다시 시험합니다.
- 업데이트로 APK가 바뀌면 `phone_link_ui_probe`의 고정 해시(`518884a1…`)와 문구가 맞지 않을 수 있습니다. 이때 0 집계는 **증거가 아닙니다.**

### 3단계: 앱 상태 (탐색 화면을 띄운 채로)

고정 문구가 영어라서 앱 언어를 먼저 맞춥니다.

```sh
A cmd locale get-app-locales com.google.ambient.streaming --user $U    # 원래 값을 기록
# [변경] 끝나면 --locales 값을 원래대로 되돌리거나 생략해 초기화
A cmd locale set-app-locales com.google.ambient.streaming --user $U --locales en-US
```

```sh
cap() { N=$(openssl rand -hex 16)
  A sh $D/phone_link_scalar_capture.sh "$1" "$N" "$D/phone_link_$2.awk" auto > "$OUT/$1.json"
  echo "$1 exit=$?"; cat "$OUT/$1.json"; }
cap notification          notification_state_v2
cap activity-v2           activity_headers_v2
cap feature-log           feature_log_counts_v2
cap permissions-streaming permission_grants_v2
cap permissions-gms       permission_grants_v2
```

**종료 코드가 0이고 JSON이 올바를 때만** 값을 사용합니다.

| 결과 | 해석 | 다음 |
| --- | --- | --- |
| `multidevice_sync_disabled` ≥ 1 | 탐색 이전에 기능이 꺼짐. **무선을 디버깅하지 말 것** | 가설 2, 4 |
| `initial_status_register_fetch_failed` ≥ 1 | Play 서비스에서 상태를 못 받음 | 가설 2, 4 |
| `state: discovering` 지속 | 앱은 탐색 중. 상대가 안 보임 | 4단계 |
| `state: waiting` | 연결 대기 중. 폰 쪽을 의심 | 0단계의 폰 항목 재확인 |
| `BLUETOOTH_SCAN` 등이 `false` | 메인 사용자 권한 부족 | 가설 5 |

권한 `null`은 거부가 아니라 "그 범위에 행이 없음"입니다. 리듀서가 보지 않는 광고 권한은 따로 봅니다.

```sh
A dumpsys package com.google.ambient.streaming | grep -E 'User [0-9]+:|BLUETOOTH_ADVERTISE|NEARBY_WIFI|LOCAL_NETWORK'
A cmd appops get --user $U com.google.ambient.streaming
```

**선택: 화면 문구 프로브.** APK를 직접 빌드한 경우에만 사용합니다. 이제 두 인자가 모두 필요합니다.

```sh
# [변경] 테스트 APK 설치. 끝나면 adb uninstall org.googlebook.port.phonelinkui
adb -s "$S" install -t --user $U phone-link-ui-probe.apk
A am instrument -w --user $U -e expected_user $U -e expected_target_uid $UIDT \
  org.googlebook.port.phonelinkui/.PhoneLinkUiProbe |
  sed -n 's/^INSTRUMENTATION_RESULT: gb_phone_link_ui_probe=//p' > "$OUT/ui.json"
cargo run --locked -p gb-framework --example phone_link_ui_probe -- \
  inspect "$OUT/ui.json" "$OUT/ui-checked.json" $U $UIDT
```

### 4단계: 90초 재현 캡처

```sh
A date +%s.%N | tee "$OUT/t0"
adb -s "$S" logcat -b main,system,events,crash -v threadtime,uid -T 1 > "$OUT/repro.log" & LP=$!
# 지금: 폰과 태블릿을 1m 안에 두고 탐색 화면을 닫았다 다시 열고 90초 기다림
sleep 90; kill $LP
A dumpsys bluetooth_manager > "$OUT/bt.txt"
A cmd wifi status           > "$OUT/wifi.txt"
A dumpsys servicediscovery  > "$OUT/nsd.txt"
A dumpsys wifip2p           > "$OUT/p2p.txt"
```

```sh
grep -nE 'Not allowed for non-active user'                 "$OUT/repro.log"  # 가설 3
grep -nE 'avc: +denied'                                    "$OUT/repro.log"  # 가설 8
grep -niE 'EPERM|Operation not permitted|LOCAL_NETWORK'    "$OUT/repro.log"  # 가설 5, 7
grep -niE 'startScan|onScanFailed|scan.*fail|advertis.*fail|hci.*(timeout|error)' "$OUT/repro.log"  # 가설 6
grep -niE 'scan|advertis' "$OUT/bt.txt" | head -60
```

`avc: denied`는 **시각과 도메인이 탐색과 일치할 때만** 의미가 있습니다. 부팅 중 거부는 흔하며 대부분 무관합니다.

### 5단계: 무선 자체를 분리

```sh
A service list | grep -iE 'bluetooth|wifi|supplicant'
A lshal 2>/dev/null | grep -iE 'bluetooth|wifi'
A pm list features | grep -iE 'bluetooth|wifi'
A 'getprop | grep -iE "init.svc.*(bluetooth|wifi|wpa)"'
```

1. 저장소의 `bluetooth_le_scan` 스위트를 `android_user: <main_user>`로 실행합니다.
2. **수신:** 다른 폰에서 BLE 광고 앱(예: nRF Connect)을 켜고 태블릿에서 보이는지 확인합니다.
3. **송신:** 태블릿에서 BLE 광고를 켜고 폰에서 보이는지 확인합니다. 기존 도구에 없는 시험이며, 탐색에는 양방향이 필요할 수 있습니다.
4. **네트워크:** 폰 핫스팟에 태블릿을 붙여 다시 시험합니다. 공식적으로 지원되는 구성입니다.

| 수신 | 송신 | 핫스팟 | 판정 |
| --- | --- | --- | --- |
| 실패 | – | – | Bluetooth HAL/펌웨어. 7절 A |
| 성공 | 실패 | – | 광고 경로 또는 vendor 기능. 7절 A |
| 성공 | 성공 | 성공 | 원래 AP의 격리 문제(가설 7) |
| 성공 | 성공 | 실패 | 무선은 정상. 가설 1, 2, 4로 돌아감 |

### 6단계: 정리

```sh
A rm -r /data/local/tmp/gb-pl
```

앱 언어를 원래 값으로 되돌리고, 바꾼 설정을 기록합니다.

## 7. 수정 계획

원칙: **한 번에 하나만 바꾸고, 6절 3~4단계를 다시 실행해 전후를 비교합니다.**

**A. Bluetooth HAL (가설 6)**
1. AIDL과 HIDL 중 무엇이 선언되고 실제로 등록되는지 비교합니다. 선언만 있고 서비스가 없으면 vendor init 문제, 서비스만 있고 선언이 없으면 VINTF 병합 문제입니다.
2. 선언 누락은 `crates/gb-framework`의 `vintf_merges`(`HalDeclarations`)로 추가합니다. **실제 구현이 없는 HAL을 선언하면 안 됩니다.**
3. 순정 Lenovo ROM에서 같은 BLE 시험을 해 하드웨어 기준선을 확보합니다.

**B. 사용자 선택 (가설 3)**
- 즉시: `am switch-user <main_user>`.
- 지속: `crates/gb-tools/examples/owner_boot_strategy.rs`의 `use-previous-user`. 한 대에서 재부팅 1회만 검증되었으므로 새 태블릿에서 다시 확인해야 합니다.

**C. 권한 (가설 5)**
- 먼저 설정 화면에서 "근처 기기"를 허용합니다.
- 로컬 네트워크 차단인지 확인만 할 때: **[변경]** `A am compat disable RESTRICT_LOCAL_NETWORK com.google.ambient.streaming`. 이 앱에서 동작하는지는 미확인이며, 시험 후 `enable`로 되돌립니다. 배포용 수정이 아닙니다.

**D. SELinux (가설 8)**
- 관찰된 거부의 주체, 대상, 권한만 담은 `.cil`을 만들고 `gb-selinux` 검증을 거칩니다.
- **`setenforce 0`이나 permissive 도메인은 쓰지 않습니다.** 저장소 도구는 Enforcing을 전제로 하며, 원인도 가려집니다.

**E. 기능 플래그와 인증 (가설 4)**
- 정상 업데이트, 로그인, 중복 세션 정리로 해결되는지만 확인합니다. 인증 우회나 지문 위조는 이 계획에 포함하지 않습니다.

### 완료 기준

1. 폰이 목록에 나타나고, 앱 하나를 실제로 열 수 있습니다.
2. `notification`이 `connected`를 보고합니다. **이것만으로는 완료가 아닙니다.**
3. 태블릿 재부팅, Bluetooth 껐다 켜기, 잠금/해제 후에도 다시 연결됩니다.
4. 그때 `devices/lenovo-tb710fu.toml`의 `phone_link`를 갱신하고, 폰 기종과 양쪽 버전을 함께 기록합니다.

### 남겨둔 개선

- BLE **광고** 프로브와 저지연 스캔 옵션
- 권한 리듀서에 `BLUETOOTH_ADVERTISE` 추가
- `gb-tools`의 `phone_link_setup` 사용자 고정 해제(5절)
- 업데이트된 APK의 해시와 문구 재고정

## 8. 출처

- Google: [Cast My Apps](https://support.google.com/googlebook/answer/16945281?hl=en), [크로스 디바이스 서비스](https://support.google.com/googlebook/answer/16945063?hl=en)
- Android: [로컬 네트워크 권한](https://developer.android.com/privacy-and-security/local-network-permission)
- 9to5Google: [2026-10-10 업데이트와 점검 항목](https://9to5google.com/2026/10/10/googlebook-android-sync-updates-samsung-support-rolling-out/), [2026-12-17 버전](https://9to5google.com/2026/12/17/googlebook-better-together-updates/)
- Chrome Unboxed: [탐색을 Play 서비스가 담당](https://chromeunboxed.com/google-is-prepping-your-phone-apps-for-googlebook-with-a-new-play-services-update/)(2차 출처), [기기 그룹 중복 사례](https://chromeunboxed.com/if-your-googlebook-better-together-features-stopped-working-you-need-to-check-this/)
- AOSP `android16-qpr2-release`:
  - `frameworks/base`: `ActivityTaskManagerService.dumpActivity`, `NotificationRecord.dump`, `NotificationShellCmd`, `UserManagerService`, `config_hsumBootStrategy`
  - `packages/modules/Bluetooth`: `Utils.checkCallerIsSystemOrActiveOrManagedUser`, `BluetoothManagerService.handleSwitchUser`, `hci_hal_impl_android.cc`
  - `system/logging`: `logcat.cpp`
  - `hardware/interfaces`: `compatibility_matrix.202504.xml`
