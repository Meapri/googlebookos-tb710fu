# TB710FU 12GB 키보드·터치패드·Tab Pen Pro 확인법

**처음에는 수정하지 않은 R2로 시험한다.** 표의 이벤트 번호와 축 범위는 정발 기기 ZUI `17.5.04.025_251127_ROW`에서 관찰한 값이다. [비교용 ROW 이미지](r2-vs-stock-image-audit.md)는 `.059_260327`, Googlebook OS Alpha 1 R2는 Android 17 `CL3B.260622.276.R2`다. R2에서의 실기 동작은 아직 확인 전이다.

| 순정 노드 | Bus · VID:PID | 관찰값과 R2 경로 |
| --- | --- | --- |
| event11 · Lenovo Keyboard Pack For Yoga Tab Keyboard | `0019` · `17ef:6271` | `lenovo_keyboard`, `msm_geni_serial`. 순정과 같은 경로에 `/system/usr/keylayout/Vendor_17ef_Product_6271.kl` 후보 |
| event12 · Lenovo Keyboard Pack For Yoga Tab Touchpad | `0019` · `17ef:6271` | X 0–3199, Y 0–1999, MT 4슬롯, `INPUT_PROP_POINTER`·`INPUT_PROP_BUTTONPAD`. 순정 실측과 같이 기본 IDC 없음 |
| event6 · NVTCapacitivePen | `001c` · `0000:0000` | `ABS_PRESSURE` 0–8191, `ABS_TILT_X/Y` 각각 −60–60. `/system/usr/keylayout/Generic.kl` 유지, 전용 IDC 없음 |
| event9 · BLE Mouse, event10 · Consumer Control | `0005` · `17ef:61a1` | 순정 `/system/usr/keylayout/Vendor_17ef_Product_61a1.kl`과 같은 경로에 클릭 시험용 KL만 제공 |
| hall_irq · 무선 충전 | 별도 경로 | `hall_detect`의 `SW_LID`, `cps_wls_charger`의 `/sys/class/power_supply/wls_tx`. KL·IDC 대상에서 제외 |

## 공용 IDC를 기본으로 넣지 않는 이유

R2는 같은 파일 종류 안에서 **VID·PID·버전 → VID·PID → 정규화한 장치명** 순으로 처음 찾은 파일을 선택한다. R2 키보드 모듈은 포고 두 노드에 같은 버전 `0010`을 지정한다. 버전별 파일이 없으면 둘 다 `/system/usr/idc/Vendor_17ef_Product_6271.idc`를 찾는다. 키보드도 이 파일을 읽지만 터치 축이 없으면 터치패드로 분류되지 않는다. KL과 IDC는 독립적으로 검색한다.

R2의 EventHub는 멀티터치 X/Y와 포인터 속성, 펜·게임패드 관련 비트를 보고 터치패드를 구분한다. `touch.deviceType = touchPad`나 `pointer`를 강제하지 않는다. 탭·스크롤은 시스템 설정부터 시험한다. 별도 `pogo-idc` 후보의 `device.internal = 0`은 **두 노드 모두** 외장으로 바꾸므로 깨우기·절전 정책을 비교할 때만 쓴다. 패드만 보정할 근거가 생기면 공용 IDC를 빼고 `/system/usr/idc/Lenovo_Keyboard_Pack_For_Yoga_Tab_Touchpad.idc`로 분리한다.

## 부팅 후 확인 순서

장착·페어링·절전 복귀 때마다 이름으로 노드를 다시 찾는다. `dumpsys input`에서 각 장치의 `KeyLayoutFile`, `ConfigurationFile`, 입력 소스와 매퍼를 확인한다. 아래 마지막 명령의 `N`은 현재 번호로 바꾸고, 시험할 키만 누른 뒤 Ctrl+C로 끝낸다. 개인 입력이나 원본 로그는 공유하지 않는다.

```sh
adb shell getevent -pl
adb shell dumpsys input
adb shell settings --user current get system touchpad_tap_to_click
adb shell settings --user current get secure stylus_buttons_enabled
adb shell getevent -lt /dev/input/eventN
```

1. **키보드와 한·영** — 실제 로그인 사용자의 입력기에 한국어·영어를 켠다. 텍스트 편집기에서 두 언어를 번갈아 입력하고 앱에서 가로채지 않는 Ctrl+Space도 시험한다. R2 기본 `368`과 HID `0x0c029d`는 이미 `LANGUAGE_SWITCH`다. 한·영 키가 `KEY_HANGEUL`(122, `0x007a`)을 내는데 전환이 안 될 때만 `keyboard --hangul`로 기존 `KANA` 한 줄을 교체한다. 오른쪽 Alt와 한자 키는 유지한다.
2. **단축키** — Meta 단독으로 앱 목록, Alt+Tab으로 창 전환, Esc로 닫기를 확인한다. Fn 잠금 전후로 재생·이전·다음, 밝기, 음량, 캡처, 잠금을 시험한다. 캡처는 `99 SYSRQ` 또는 HID `0x0c0065 SCREENSHOT`을 대조한다. Lenovo 전용 키는 `MSC_SCAN`과 뒤따르는 `EV_KEY`를 짝지어 본다. `0x0c038e` 잠금, `0x0c0391` 마이크 음소거, `0x0c0394` 전체 화면을 구분한다. `KEY_UNKNOWN`(240)만으로 기능을 정하지 않는다.
3. **터치패드** — `Touchpad Input Mapper`와 커서를 확인한다. 물리 클릭·드래그, 탭 클릭 설정 켜기/끄기, 두 손가락 우클릭·스크롤·핀치, 지원 앱의 다중 손가락 동작을 시험한다. 타이핑 중 손바닥이 닿아도 커서가 튀거나 클릭되지 않고, 입력을 멈춘 뒤 바로 조작되는지 본다. 탈착 3회와 절전 복귀 후 키보드도 함께 재검사한다.
4. **필기** — BLE 연결 전후 각각 호버, 네 모서리, 화면 회전을 시험한다. 약하게→세게→약하게 그으며 원시 필압과 앱의 굵기 변화를 비교한다. 두 방향으로 펜을 기울여 X/Y 부호 변화와 앱의 기울기 반응을 보고, 손바닥을 대도 추가 획·확대가 생기지 않는지 확인한다. R2 램디스크의 `nt36532_ts.ko`는 초기 4095에서 8191로 재등록할 수 있다. 4095에 머물면 장치 재등록과 햅틱 설정 경로부터 조사한다. IDC로 필압 배율을 고정하지 않는다.
5. **BLE 버튼과 충전** — 두 BLE 노드에서 짧은 클릭·길게 누름·두 번 누름을 구분한다. 짧은 클릭에 `MSC_SCAN 0x0c0614`와 키 누름·뗌이 확인될 때만 `pen-click`을 시험한다. R2는 `STYLUS_BUTTON_PRIMARY`를 시스템 정책에서 처리하므로 버튼 인식과 앱 동작을 따로 기록한다. 자석 부착·분리 때 홀 변화와 실제 배터리 증가도 따로 확인한다.

[렌더링·검증 명령](../patches/tb710fu/peripherals/README.md)으로 후보를 하나씩 만든다. 패키징 시 `--with-peripherals`를 선택하면 기본 키보드 KL·공용 IDC·BLE 클릭 KL이 함께 들어간다. 회귀가 생기면 후보를 뺀 기준 빌드에서 같은 동작을 반복한다.
