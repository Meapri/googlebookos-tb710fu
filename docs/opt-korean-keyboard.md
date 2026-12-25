# TB710FU 한국어 키보드 최적화 (한/영 전환·단축키·기능키·KCM 검증)

대상 하드웨어는 **Lenovo Keyboard Pack For Yoga Tab (`17ef:6271`, 포고핀 UART)**, 대상 OS는 **Googlebook OS Alpha 1 R2 (Android 17)**, 비교 기준은 순정 **ZUI `17.5.04.059` ROW**다.

## 1. 결론 및 권장 설정 (한/영 키가 안 될 때)

실기 확인 기준 R2에 로드된 기본 `Vendor_17ef_Product_6271.kl`은 스캔코드 `122 → KANA`, `123 → EISU`, `100 → ALT_RIGHT`로 매핑되어 있고, Gboard Desktop은 한국어 2벌식이 설치되어 있으나 `enable_right_alt_key_toggle_korean_english=false`가 기본값이다.

물리 **한/영** 키가 실제로 보내는 스캔코드(`122` 또는 `100`)에 따라 원인과 해법이 다르다.

| 물리 한/영 키 출력 | 현재 증상 원인 | 권장 해법 |
| --- | --- | --- |
| **스캔 `122` (`KEY_HANGEUL`, `0x007a`)** | KL이 `122 → KANA (218)`로 매핑하지만 Android 17 `KeyGestureController`와 Gboard 한국어 모두 `KANA`를 무시함 (일본어 전용) | **안전 KL 패치 적용**: [`hangul-122.patch`](../patches/tb710fu/opt/keyboard/hangul-122.patch) (`122 KANA → LANGUAGE_SWITCH`). `100 ALT_RIGHT`는 그대로 유지 |
| **스캔 `100` (`KEY_RIGHTALT`, `0x0064`)** | Gboard 기본값 `enable_right_alt_key_toggle_korean_english=false`로 인해 오른쪽 Alt 단독 입력이 언어 전환으로 연결되지 않음 | **1순위(권장, KL 부작용 없음)**: Gboard에서 **설정 → 언어 → 한국어 → 실제 키보드 설정 → "오른쪽 Alt 키를 사용하여 한국어와 영어 간에 전환"** 켜기.<br>**2순위(선택, OS 전역 강제)**: 타 IME 포함 시스템 전역 `LANGUAGE_SWITCH`가 필요하면 [`hangul-122-and-alt-right-100.patch`](../patches/tb710fu/opt/keyboard/hangul-122-and-alt-right-100.patch) 적용 (단, 오른쪽 Alt 수정자 기능 상실) |

> **가장 깔끔한 기본 조합**: **`hangul-122.patch` 적용 + Gboard "오른쪽 Alt 키를 사용하여 한국어와 영어 간에 전환" ON**.
> - 물리 키가 `122`를 보내면 KL의 `LANGUAGE_SWITCH (204)`로 즉시 동작한다.
> - 물리 키가 `100`을 보내면 Gboard의 `ToggleKoreanEnglishShortcutRegisterModule`이 `ALT_RIGHT (58)`를 한↔영 전용 토글로 처리한다 (언어가 3개 이상이어도 한↔영만 왕복).
> - Gboard에 물리 Alt 키로 이모지를 여는 옵션(`enable_emoji_alt_physical_key`)이 켜져 있으면 충돌 방지를 위해 끄는 것을 권장한다.
> - 기본 조합 단축키로는 **Shift+Space** (Gboard 내장)와 **Ctrl+Space** (`Generic.kcm` + Android `KeyGestureController`)가 추가 패치 없이 이미 동작한다.

## 2. 실기 물리 한/영 키 스캔코드 1줄 확인법

포고 키보드를 장착한 상태에서 아래 한 줄을 실행하고 **한/영 키만 한 번 눌렀다 뗀 뒤 `Ctrl+C`**로 종료한다.

```sh
adb shell 'DEV=$(getevent -pl 2>/dev/null | awk "/^add device/{d=\$3} /Lenovo Keyboard Pack For Yoga Tab Keyboard/{sub(/:$/,\"\",d); print d; exit}"); echo "Monitoring $DEV (한/영 키를 누른 뒤 Ctrl+C)"; getevent -lt "$DEV"'
```

출력 판별:
- `EV_KEY  KEY_HANGEUL   DOWN/UP` (스캔코드 **`122` / `0x007a`**) → **`hangul-122.patch`** (안전 권장) 적용 대상.
- `EV_KEY  KEY_RIGHTALT  DOWN/UP` (스캔코드 **`100` / `0x0064`**) → **1순위: Gboard 오른쪽 Alt 한/영 전환 설정 ON**, 2순위(OS 전역 필요 시): **`hangul-122-and-alt-right-100.patch`**.
- `EV_KEY  KEY_HANJA     DOWN/UP` (스캔코드 **`123` / `0x007b`**) → 한자 키 (아래 3.3절 참고).

현재 로드된 KL 파일과 Gboard 설정 확인:

```sh
adb shell dumpsys input | grep -A 8 "Lenovo Keyboard Pack For Yoga Tab Keyboard"
```

## 3. 바이너리·프레임워크 검증 근거

### 3.1 커널 모듈 `lenovo_keyboard.ko` (순정 `.059` `super_8.img` 및 R2 `vendor_boot.img` 동일)

두 이미지의 `lenovo_keyboard.ko`는 바이트 단위 동일(`SHA-256: 99ee8b71b66e4aa57aeee7bdab478ea2be1823753db72c263175fc4322bf9530`, 104,272 bytes)이다.

1. **표준 HID 키 (`lenovo_kb_keyboard_report` + `.rodata+0x310` `hid_to_sc[256]`)**:
   - Modifier 바이트 bit 6 및 `hid_to_sc[0xe6]` → Linux 스캔코드 **`100` (`KEY_RIGHTALT`)**.
   - `hid_to_sc[0x90]` (HID LANG1) → Linux 스캔코드 **`122` (`KEY_HANGEUL`)**.
   - `hid_to_sc[0x91]` (HID LANG2) → Linux 스캔코드 **`123` (`KEY_HANJA`)**.
   - `hid_to_sc[0x46]` → `99` (`KEY_SYSRQ`, R2에서 스크린샷 동작), `0xe8..0xef` → 미디어 재생/이전/다음/음량, `0xf9` → `152` (`KEY_SCREENLOCK`, R2 `LOCK`).
2. **기능행·커스텀 키 (`lenovo_kb_cuskey_report` + `.rodata+0x410` `custom_key_map[16]`)**:

| `custom_key_map` 입력 HID | 드라이버 출력 이벤트 | 순정 `6271.kl` | R2 `Generic.kl` / `6271.kl` 처리 상태 |
| --- | --- | --- | --- |
| `0x00e2`, `0x00ea`, `0x00e9` | `EV_KEY` `113`, `114`, `115` | `LENOVO_VOLUME_MUTE`, `VOLUME_DOWN/UP` | R2 `VOLUME_MUTE`, `VOLUME_DOWN`, `VOLUME_UP` (정상; `LENOVO_VOLUME_MUTE`는 R2 미지원) |
| `0x0224` | `EV_KEY` `158` | `BACK` | R2 `BACK` (정상) |
| `0x0070`, `0x006f` | `MSC_SCAN 0x0c0070/6f` + `KEY_UNKNOWN(240)` | `BRIGHTNESS_DOWN`, `BRIGHTNESS_UP` | R2 `Generic.kl`에 `FALLBACK_USAGE_MAPPING` 이미 포함 (정상) |
| `0x038e` | `MSC_SCAN 0x0c038e` + `240` | `SCREEN_LOCK` | **`6271.kl`에 `LOCK` 추가** (R2 `KeyGestureController` 잠금 동작) |
| `0x0391` | `MSC_SCAN 0x0c0391` + `240` | `MUTE` (마이크 음소거) | **`6271.kl`에 `MUTE` 추가** (R2 `KEYCODE_MUTE=91`) |
| `0x0394` | `MSC_SCAN 0x0c0394` + `240` | `FULL_SCREEN` | **`6271.kl`에 `FULLSCREEN` 추가** (R2 `KEY_GESTURE_TYPE_TOGGLE_FULLSCREEN=82`) |
| `0x0392` | `MSC_SCAN 0x0c0392` + `240` | `TP_MUTE` | **미매핑 유지**: 순정 `lenovo_keyboard.xml`에서 `support_touchpad_toggle="false"`이며 R2 `libinput.so`에 `TP_MUTE`/`TOUCHPAD_TOGGLE` 키코드 없음 |
| `0x0395/97/98/99` | `MSC_SCAN 0x0c0395/97/98/99` + `240` | `SPLIT_SCREEN`, `SUPER_CONNECT`, `APP1`, `APP2` | **미매핑 유지**: ZUI 전용 라벨로 R2 `libinput.so` / `KeyEvent` 미지원 |
| `0x0390`, `0x0393` | `MSC_SCAN 0x0c0390/93` + `240` | 순정 `6271.kl` 미정의 | 미매핑 유지 |

> `lenovo_kb_cuskey_report`는 위 16개 외의 Consumer HID 코드를 무시한다. 지구본(`0x0c029d`), 이모지(`0x0c00d9`), Consumer 스크린샷(`0x0c0065`)은 `Generic.kl` fallback 선언이 유지되지만, `17ef:6271` 하드웨어 스크린샷은 `hid_to_sc[0x46] → 99 (SYSRQ)` 경로를 탄다. 접힘/복원 이벤트(`lenovo_kb_enkey_report`의 `654`/`655`) 역시 R2에 대응 라벨이 없어 비워 둔다.

### 3.2 Android 17 `KeyGestureController` · `Generic.kcm` · `InputDevices.apk`

- **`services.jar` (`KeyGestureController`)**:
  - `interceptCapturableShortcuts`: `KEYCODE_LANGUAGE_SWITCH (204)` (단독 또는 Shift 조합) → `KEY_GESTURE_TYPE_LANGUAGE_SWITCH (23)` 실행.
  - `interceptUnhandledShortcuts`: `KEYCODE_SPACE (62)` + `Ctrl` (`0x1000`) → `KEY_GESTURE_TYPE_LANGUAGE_SWITCH (23)` 실행 (`Generic.kcm`의 `key SPACE { ctrl: fallback LANGUAGE_SWITCH }`와 연동).
  - `KEYCODE_KANA (218)`, `KEYCODE_EISU (212)`, 단독 `KEYCODE_ALT_RIGHT (58)`은 시스템 단축키로 가로채지 않음.
- **`/system/usr/keychars/` 및 `InputDevices.apk`**:
  - R2 `InputDevices.apk` 및 Gboard `res/*.kcm`에는 한국어 `.kcm`이 없다. 이는 정상 동작이며, 안드로이드에서 한국어 2벌식/3벌식 조합은 영문 QWERTY 물리 키코드를 받아 Gboard IME(`HmmKoreanDecodeProcessor`)가 소프트웨어로 조합한다. 따라서 별도 `.kcm` 패치는 필요하지 않다.

### 3.3 Gboard Desktop (`LatinIMEGoogleDesktopPrebuilt.apk`)

- **`SwitchLanguageShortcutRegisterModule` (`Lpie`)** — 상시 활성:
  - `KEYCODE_LANGUAGE_SWITCH (204)` 및 `Shift_Left/Right + Space` (`59/60 + 62`)를 언어 전환으로 처리.
- **`ToggleKoreanEnglishShortcutRegisterModule` (`Lpij` / `Lpik`)** — `enable_right_alt_key_toggle_korean_english` (`res/Dam.xml`) 연동:
  - 설정이 `true`이고 Gboard에 `ko`와 `en`/`zz` 입력기가 모두 활성화되어 있으면 **`KEYCODE_ALT_RIGHT (58)`** (단독 입력, `META_ALT_RIGHT_ON`)과 **`KEYCODE_LANGUAGE_SWITCH (204)`**를 `last_used_korean_ime` ↔ `last_used_english_ime` 전용 토글로 등록한다.
- **`Livo` (`enable_emoji_alt_physical_key`)**:
  - 켜져 있으면 `ALT_LEFT (57)`/`ALT_RIGHT (58)` 단독 탭에 이모지 키보드를 등록하므로, Right Alt 한/영 전환 사용 시 꺼 두는 것이 깔끔하다.
- **한자 키 (`123 EISU`, `KEYCODE_EISU = 212`)**:
  - R2 `KeyGestureController`와 Gboard 한국어 디코더 모두 `KEYCODE_EISU`를 한자 변환에 사용하지 않는다(일본어 IME 전용). 호환성 유지를 위해 `key 123 EISU`는 변경하지 않는다.

## 4. KL 패치 후보 및 정확한 Diff

기준 파일은 `patches/tb710fu/peripherals/render.py keyboard <R2 Generic.kl>`로 생성한 기본 `Vendor_17ef_Product_6271.kl` (`SHA-256: 10fbbed0b1c59519ade4ac07effa623abd45ca1c7d5f293be0576e26e1010e2d`)이다.

### 4.1 안전 권장 패치 — `patches/tb710fu/opt/keyboard/hangul-122.patch`

`patches/tb710fu/peripherals/render.py keyboard --hangul` 출력과 바이트 단위 동일하다. `100 ALT_RIGHT`를 보존하므로 Gboard의 오른쪽 Alt 한/영 토글 및 `Alt_R` 조합과 충돌하지 않는다.

```diff
--- a/system/usr/keylayout/Vendor_17ef_Product_6271.kl
+++ b/system/usr/keylayout/Vendor_17ef_Product_6271.kl
@@ -141,7 +141,7 @@
 key 119   BREAK
 key 120   RECENT_APPS
 key 121   NUMPAD_COMMA
-key 122   KANA
+key 122   LANGUAGE_SWITCH
 key 123   EISU
 key 124   YEN
 key 125   META_LEFT
```

### 4.2 선택 패치 (주의: `ALT_RIGHT` 재매핑) — `patches/tb710fu/opt/keyboard/hangul-122-and-alt-right-100.patch`

> **주의**: 물리 한/영 키가 스캔 `100` (`KEY_RIGHTALT`)을 보내는 것이 `getevent`로 확인되었고, Gboard 설정(`enable_right_alt_key_toggle_korean_english=true`) 대신 **OS 전역 `LANGUAGE_SWITCH`** 동작이 필요할 때만 사용한다. 적용 시 물리 오른쪽 Alt 키는 `ALT_RIGHT` 수정자(AltGr·`Alt_R+Tab` 등)로 동작하지 않는다(왼쪽 Alt는 정상 유지).

```diff
--- a/system/usr/keylayout/Vendor_17ef_Product_6271.kl
+++ b/system/usr/keylayout/Vendor_17ef_Product_6271.kl
@@ -119,7 +119,7 @@
 key 97    CTRL_RIGHT
 key 98    NUMPAD_DIVIDE
 key 99    SYSRQ
-key 100   ALT_RIGHT
+key 100   LANGUAGE_SWITCH
 # key 101 "KEY_LINEFEED"
 key 102   MOVE_HOME
 key 103   DPAD_UP
@@ -141,7 +141,7 @@
 key 119   BREAK
 key 120   RECENT_APPS
 key 121   NUMPAD_COMMA
-key 122   KANA
+key 122   LANGUAGE_SWITCH
 key 123   EISU
 key 124   YEN
 key 125   META_LEFT
```

## 5. 생성 및 오프라인 검증 명령

| 후보 (`--variant`) | 패치 파일 | 변경 내용 | 검증된 출력 SHA-256 |
| --- | --- | --- | --- |
| 기본 (참고) | `peripherals/render.py keyboard` | `0x0c038e LOCK`, `0x0c0391 MUTE`, `0x0c0394 FULLSCREEN` | `10fbbed0b1c59519ade4ac07effa623abd45ca1c7d5f293be0576e26e1010e2d` |
| `hangul` **(안전 권장)** | `hangul-122.patch` | 위 + `122 KANA → LANGUAGE_SWITCH` | `8211ae48b55f814291e7b34e2f83158e9097aacd62f7b3d1420145ed14886371` |
| `hangul-and-alt-right` **(선택/주의)** | `hangul-122-and-alt-right-100.patch` | 위 + `100 ALT_RIGHT → LANGUAGE_SWITCH` | `664477c8fec06588ba6060139ce875440c1b4d4728573ad6bc5b7d1812171a46` |

```sh
# 1) 오프라인 자가 검증 (내장 테스트 벡터)
python3 patches/tb710fu/opt/keyboard/verify_korean_kl.py

# 2) R2 Generic.kl 원본 대조 검증 (SHA-256 + forward/reverse git apply + peripherals/render.py 일치 확인)
python3 patches/tb710fu/opt/keyboard/verify_korean_kl.py --generic /path/to/r2/system/usr/keylayout/Generic.kl

# 3) KL 파일 스테이징 (권한 0644, 기본 안전 변형)
python3 patches/tb710fu/opt/keyboard/render_korean_kl.py /path/to/r2/system/usr/keylayout/Generic.kl \
  --variant hangul --out-dir /tmp/stage-ko-safe

# 4) 선택 변형 스테이징 (scan 100이 한/영 키이고 OS 전역 전환을 원할 때만)
python3 patches/tb710fu/opt/keyboard/render_korean_kl.py /path/to/r2/system/usr/keylayout/Generic.kl \
  --variant hangul-and-alt-right --out-dir /tmp/stage-ko-altright
```
