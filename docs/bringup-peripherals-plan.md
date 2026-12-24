# Yoga Tab 12GB(TB710FU) 주변기기 브링업 계획

대상은 개인이 구매한 Lenovo Yoga Tab 12GB(TB710FU)와 정품 키보드 팩(포고핀 키보드·터치패드), Lenovo Tab Pen Pro, 블루투스 오디오, USB-C 화면 출력입니다.

**지금 상태: 이 태블릿에서 직접 확인한 것은 아직 없습니다.** 아래 스크립트도 모의(mock) `adb`로만 시험했고 실제 태블릿에서는 실행한 적이 없습니다. 이 문서에서 **[추정]**이라고 적은 내용은 기준선을 캡처한 뒤 맞는지 확인해야 합니다.

## 먼저 할 일

1. **플래시하기 전에 순정 ZUI에서 기준선을 캡처합니다.** Googlebook OS를 설치하면 순정 `system`, `product`, `system_ext`가 사라져서 다시 만들 수 없습니다.
2. 키보드, 터치패드, 펜, 블루투스, 외부 화면이 기준선에 모두 `seen`으로 나오는지 확인합니다.
3. 설치한 뒤 `verify-12gb-peripherals.sh --diff`로 빠진 드라이버와 설정 파일을 찾습니다.
4. 키보드 → 터치패드 → 펜 → 블루투스 → 화면 출력 → 절전 순서로 하나씩 해결합니다.

| 파일 | 용도 |
| --- | --- |
| [`scripts/capture-stock-baseline.sh`](../scripts/capture-stock-baseline.sh) | 순정 ZUI 상태를 읽어 `artifacts/stock-baseline/<시각>/`에 저장 |
| [`scripts/verify-12gb-peripherals.sh`](../scripts/verify-12gb-peripherals.sh) | Googlebook OS에서 같은 항목을 읽고 요약, 순정과 비교 |
| [`devices/lenovo-tb710fu-12gb.toml`](../devices/lenovo-tb710fu-12gb.toml) | 이 태블릿의 프로필. 확인 전 항목은 모두 `unknown` |

두 스크립트는 태블릿을 읽기만 합니다. 설정을 바꾸거나 파일을 넣거나 재부팅하지 않습니다.

## 1. 알고 있는 것과 모르는 것

| 항목 | 알고 있는 것 | 아직 모르는 것 |
| --- | --- | --- |
| 메모리 | Lenovo 사양표에 8GB와 12GB 모델이 있음 | Alpha 1 문서는 8GB만 지원 대상으로 적음. 12GB 동작은 미검증 |
| 순정 버전 | 설치에는 `ZUI_17.5.04.059_260327_ROW`와 슬롯 A가 필요함 | 이 태블릿의 현재 버전과 슬롯 |
| 키보드 연결 | 3접점 포고핀으로 전용 키보드 팩을 연결함 | 통신 방식, 드라이버 이름, 터치패드 장치 구성 |
| 펜 | 필압 8192단계, 기울기, 더블탭, 햅틱, 무선 충전 | 펜 통신 규격, 더블탭·햅틱이 전달되는 경로 |
| 블루투스 | 5.4 | 이 포트에서의 페어링, 음악, 통화 |
| USB-C | 5Gbps, 충전, DP-Out, 오디오. 포트는 1개 | 최대 해상도, 이 포트에서의 동작 |
| 커버 감지 | 홀 센서가 있음 | 이 포트에서 덮개 이벤트가 나오는지 |

8GB 개발 기기에서 통과한 결과는 이 태블릿의 결과가 아닙니다. 업스트림도 블루투스, 외부 화면, 펜, 깊은 절전은 충분히 시험하지 못했다고 적고 있습니다([알려진 문제](../releases/alpha1/KNOWN_ISSUES.md)).

### 설치하면 무엇이 바뀌는가

[설치 문서](../releases/alpha1/INSTALL.md) 기준입니다. 문제가 생겼을 때 어디를 볼지 여기서 갈립니다.

| 구분 | 파티션 | 주변기기에 미치는 영향 |
| --- | --- | --- |
| 도너 것으로 교체 | `system`, `product`, `system_ext` | 여기 있던 Lenovo 키보드·펜 앱, 서비스, IDC/KL 파일이 사라짐 |
| 준비된 이미지로 다시 기록 | `vendor`, `boot`, `init_boot`, `vendor_boot` | 커널이 바뀌므로 순정 드라이버 모듈이 모두 올라오는지 확인해야 함 |
| 그대로 유지 | `odm`, `dtbo`, 모듈 파티션, 모뎀 | 하드웨어 설명과 모듈 파일은 남음 |

포트의 [통합 설정](../patches/mica-lenovo-tb710fu-deep-integration.toml)에는 `vendor.lenovo.hardware.keyboard`, `touchscreen`, `usb`, `display` HAL 이름이 선언돼 있습니다. 선언만으로 HAL이 실행 중이라고 볼 수는 없습니다. HAL이 살아 있어도, 순정에서 그 HAL을 부르던 Lenovo 앱이나 서비스가 없어서 기능이 켜지지 않을 수 있습니다 **[추정]**.

## 2. 플래시 전: 순정 기준선 캡처

### 준비

1. 설정에서 개발자 옵션을 켜고 **USB 디버깅**을 허용합니다.
2. **무선 디버깅**도 켭니다. USB-C 포트가 하나뿐이라 모니터를 연결하면 USB로 ADB를 쓸 수 없습니다.
3. 무선으로 연결합니다. 주소와 코드는 태블릿의 무선 디버깅 화면에 나옵니다.

   ```sh
   adb pair 태블릿IP:페어링포트
   adb connect 태블릿IP:연결포트
   adb devices
   ```

4. 주변기기를 **모두 붙인 상태**로 만듭니다.
   - 키보드 팩을 포고핀에 붙이고 키와 터치패드가 반응하는지 확인합니다.
   - 펜을 충전하고 페어링한 뒤 화면에 써 봅니다.
   - 블루투스 이어폰이나 스피커를 연결하고 음악을 재생합니다.
   - USB-C로 모니터를 연결하고 화면이 나오는지 확인합니다.

### 실행

```sh
./scripts/capture-stock-baseline.sh -s 기기이름 --label keyboard+pen+bt+dp
```

`-s`에는 `adb devices`에 나온 이름을 넣습니다. 에뮬레이터 등 다른 기기가 함께 연결돼 있으면 반드시 필요합니다. TB710FU가 아니거나 이미 Googlebook OS인 기기에서는 실행을 거부합니다.

키보드와 모니터를 떼고 `--label none`으로 한 번 더 캡처해 두면 좋습니다. 두 결과의 차이가 곧 키보드와 펜의 장치 이름입니다.

```sh
diff 첫번째/raw/getevent.txt 두번째/raw/getevent.txt
```

### 플래시 전 통과 조건

- [ ] `base` 줄이 `matches the stock base Alpha 1 requires`이고 슬롯이 `_a`입니다. 다르면 설치 도구가 거부하므로 진행하지 않습니다.
- [ ] 메모리가 약 11GiB로 나옵니다.
- [ ] 여섯 가지 주변기기가 모두 `seen`입니다. `NOT SEEN`이면 연결을 확인하고 다시 캡처합니다.
- [ ] `required capture ... denied`가 없습니다. 있으면 그 항목은 나중에 비교할 수 없습니다.
- [ ] 기준선 폴더를 다른 디스크에도 복사했습니다.
- [ ] **기준선과 별개로** 순정 파티션 전체 백업과 시험해 본 EDL 복구 방법이 있습니다. 기준선으로는 태블릿을 복구할 수 없습니다.

`pen digitizer`가 `UNKNOWN`이면 터치스크린 장치가 펜 입력까지 함께 보내는 구조일 수 있습니다. 이때는 순정에서 펜을 화면에 댄 채 `adb shell getevent -l`로 어느 장치가 반응하는지 적어 둡니다.

### 나중에 쓰는 파일

| `raw/` 안의 파일 | 쓰는 곳 |
| --- | --- |
| `getevent.txt`, `dumpsys_input.txt` | 키보드·터치패드·펜의 이름, 버스, 사용 중인 KL/IDC |
| `input_config.txt`, `input_config_text.txt` | IDC/KL/KCM 목록과 **파일 내용**. 설치 후 옮길 원본 |
| `modules.txt`, `module_files.txt` | 순정에서 올라온 드라이버와 모듈 파일 |
| `peripheral_nodes.txt`, `devicetree_nodes.txt`, `bus_devices.txt` | 홀·포고·펜 관련 노드 이름 |
| `bluetooth.txt`, `audio.txt`, `audio_policy.txt` | 프로필, 코덱, 오디오 경로 |
| `typec.txt`, `drm.txt`, `display.txt`, `usb.txt` | USB-C 상태와 화면 출력 |
| `suspend.txt`, `suspend_control.txt` | 절전 횟수와 깨어난 원인 |

## 3. 플래시 후: 검증과 비교

기준선 때와 **같은 주변기기를 붙이고** 실행합니다.

```sh
./scripts/verify-12gb-peripherals.sh -s 기기이름 --label keyboard+pen+bt+dp \
  --diff artifacts/stock-baseline/<시각>
```

| 표시 | 뜻 | 할 일 |
| --- | --- | --- |
| `PASS` | 시스템 기록에 보임. **기능이 잘 된다는 뜻은 아님** | 아래 수동 시험으로 확인 |
| `WARN` | 없거나, 끊겼거나, 순정과 다름 | 연결부터 다시 확인하고 원인을 찾음 |
| `UNKNOWN` | 권한이 막혔거나 정보가 부족해 판단할 수 없음 | 고장으로 단정하지 않음 |

종료 코드는 `0`이 모두 PASS, `2`가 WARN 또는 UNKNOWN 있음, `1`이 실행 오류입니다. 빠진 항목의 전체 목록은 결과 폴더의 `diff/`에 있습니다.

### Terminal(VM) 항목

- `/dev/gunyah`가 없으면 Terminal VM을 시작할 수 없습니다.
- `gb_vm_pool_mib`는 R2 커널에서 `2048`이어야 합니다. 이보다 크거나 홀수이면 커널이 예약 메모리를 끕니다([`gb-ram-pool.c`](../patches/tb710fu/kernel/gb-ram-pool.c)).
- **12GB라고 해서 R2 커널에 `4096`을 넣으면 안 됩니다.** 4GiB는 별도 초안 커널이 있어야 하며 아직 실기기에서 부팅한 적이 없습니다([메모리 정책](../patches/tb710fu/terminal/memory-policy.md)).
- 일반 `adb shell`은 커널 명령줄과 커널 로그를 읽지 못할 때가 많습니다. 그래서 두 항목의 `UNKNOWN`은 흔한 결과입니다.

## 4. 진행 순서

| 단계 | 목표 | 다음으로 넘어가는 조건 |
| --- | --- | --- |
| 0 | 순정 기준선 | 2장의 통과 조건을 모두 만족 |
| 1 | 부팅, ADB, 터치 | `Platform`이 모두 PASS이고 무선 ADB가 재부팅 후에도 연결됨 |
| 2 | 드라이버 | `loaded modules`에서 주변기기 관련 누락을 모두 설명하거나 해결 |
| 3 | 키보드, 터치패드 | 5.1, 5.2 수동 시험 통과 |
| 4 | 펜 | 5.3 수동 시험 통과 |
| 5 | 블루투스 오디오 | 5.4 수동 시험 통과 |
| 6 | 화면 출력 | 5.5 수동 시험 통과 |
| 7 | 절전과 복귀 | 5.6 수동 시험 통과. 앞의 모든 기능이 복귀 후에도 동작 |

2단계를 먼저 하는 이유는 드라이버 하나가 빠지면 여러 기능이 함께 멈추기 때문입니다. 한 번에 하나만 바꾸고, 바꿀 때마다 `--diff`를 다시 실행합니다.

## 5. 기능별 계획

문제는 아래쪽부터 확인합니다. 아래 단계가 실패하면 위 단계는 볼 필요가 없습니다.

> 드라이버 모듈 → 입력/화면 장치 → 설정 파일(IDC/KL)·HAL → Android 서비스 → 앱에서 실제 동작

### 5.1 포고핀 키보드

접점이 3개라서 선 4개를 쓰는 일반 USB 2.0 연결은 아닐 가능성이 큽니다. Lenovo 전용 드라이버가 신호를 받아 키보드 장치를 만드는 구조로 보입니다 **[추정]**. USB 키보드처럼 꽂으면 바로 잡힌다고 기대하면 안 됩니다.

| 증상 | 먼저 볼 곳 | 조치 |
| --- | --- | --- |
| 키보드 장치가 없음 | `diff/missing-modules.txt`, `missing-peripheral-nodes.txt` | 빠진 모듈이 로드되지 않는 이유 확인. 커널 버전, 심볼, 서명 순으로 봄 |
| 모듈은 있는데 장치가 없음 | `diff/missing-hal-services.txt`의 `keyboard` HAL | HAL이 뜨는지, 전원을 켜 주던 Lenovo 서비스가 필요한지 확인 |
| 입력은 되지만 일부 키가 다름 | `files in use`, `diff/missing-input-config.txt` | 순정 KL/KCM을 `input_config_text.txt`에서 찾아 추가 |
| 뗐다 붙이면 안 됨 | 연결 전후의 `getevent.txt` 비교 | 연결 감지 인터럽트와 드라이버 재초기화 확인 |

키가 실제로 들어오는지는 이렇게 봅니다.

```sh
adb shell getevent -l
```

**수동 시험**

- [ ] 모든 글자, 숫자, 기호 키와 Shift·Ctrl·Alt 조합
- [ ] 한/영 전환과 한글 입력
- [ ] 밝기, 음량 등 상단 특수 키와 Caps Lock 표시등
- [ ] 키를 길게 누르기, 여러 키를 빠르게 치기
- [ ] 떼고 붙이기 10회, 붙인 채 재부팅, 붙인 채 절전 후 복귀
- [ ] 키보드를 떼면 화면 키보드가 나타남

### 5.2 터치패드

키보드와 같은 드라이버가 만들 가능성이 큽니다 **[추정]**. 키보드가 해결된 다음에 봅니다.

| 증상 | 먼저 볼 곳 | 조치 |
| --- | --- | --- |
| 터치패드 장치가 없음 | 순정 `getevent.txt`의 장치 이름 | 순정에서 `mouse`로 잡혔는지 확인. 그렇다면 터치패드가 아닌 마우스로 다뤄야 함 |
| 화면 터치처럼 동작 | `INPUT_PROP_POINTER` 유무, IDC | 순정 IDC 적용 |
| 두 손가락 스크롤이 안 됨 | `ABS_MT_*` 항목 | 드라이버가 여러 손가락 좌표를 보내는지 확인 |

**수동 시험**

- [ ] 이동, 클릭, 오른쪽 클릭, 끌어서 옮기기
- [ ] 두 손가락 스크롤, 확대·축소, 세 손가락 제스처
- [ ] 글자를 치는 동안 커서가 튀지 않음

#### IDC/KL 파일을 옮길 때

- Android는 `/product/usr` → `/system_ext/usr` → `/odm/usr` → `/vendor/usr` → (지정된 경우) APEX → `/system/usr` → `/data/system/devices` 순서로 찾고 처음 발견한 파일을 씁니다.
- 파일 이름은 `Vendor_XXXX_Product_XXXX_Version_XXXX`, `Vendor_XXXX_Product_XXXX`, 장치 이름 순으로 찾습니다. 장치 이름의 영문·숫자·`-`·`_`가 아닌 글자는 `_`로 바뀝니다.
- 순정 파일이 `/system`, `/product`, `/system_ext`에 있었다면 설치 후 없어집니다. 필요한 파일만 포트의 `system_ext` 이미지에 추가하는 방법을 먼저 검토합니다. 범용 파일인 `Generic.kl`은 도너 것과 다른 것이 정상이므로 덮어쓰지 않습니다.
- Lenovo 원본 파일은 이 저장소에 커밋하지 않습니다.

### 5.3 Tab Pen Pro

펜 기능은 둘로 나눠서 봅니다. 화면에 쓰는 기능은 터치 컨트롤러가 처리합니다. 더블탭 버튼, 햅틱, 배터리 표시는 블루투스를 쓸 가능성이 큽니다 **[추정]**. 하나가 안 된다고 다른 하나까지 고장으로 보지 않습니다.

| 증상 | 먼저 볼 곳 | 조치 |
| --- | --- | --- |
| 펜이 전혀 인식되지 않음 | `pen digitizer`, 빠진 터치 모듈 | 펜 충전과 순정 동작 확인, 터치 펌웨어 로드 확인 |
| 펜 장치는 있는데 이벤트가 없음 | `touchscreen` HAL | 순정에서 펜 모드를 켜 주던 서비스가 있는지 확인 |
| 써지지만 필압이 없음 | `ABS_PRESSURE` 값의 변화 | 드라이버와 IDC 확인 |
| 손바닥이 함께 눌림 | `BTN_TOOL_PEN`(출력에는 `BTN_DIGI`) | 펜이 손가락으로 분류되는지 확인 |
| 더블탭·햅틱만 안 됨 | 블루투스 연결 목록, `oem_packages.txt` | Lenovo 펜 앱이 처리하던 기능인지 확인. 그렇다면 별도 구현이 필요 |

**수동 시험**

- [ ] 화면에 닿기 전 포인터 표시(호버)
- [ ] 약하게·세게 썼을 때 선 굵기 변화, 기울이기
- [ ] 손바닥을 대고 쓰기, 화면 네 모서리의 위치 정확도
- [ ] 화면을 네 방향으로 돌린 뒤 위치 정확도
- [ ] 태블릿에 붙여 충전, 더블탭, 햅틱
- [ ] 절전에서 복귀한 직후 바로 쓰기

### 5.4 블루투스 오디오

| 증상 | 먼저 볼 곳 | 조치 |
| --- | --- | --- |
| 블루투스가 켜지지 않음 | `bluetooth` HAL, `btpower` 등 빠진 모듈 | 펌웨어 로드와 HAL 버전 확인 |
| 켜지지만 검색·페어링 실패 | `avc.txt`, 펌웨어 | 다른 기기로도 시험해 상대 기기 문제를 제외 |
| 연결됐는데 소리가 없음 | `Bluetooth audio`, `audio_policy.txt` | 개발자 옵션의 **블루투스 A2DP 하드웨어 오프로드 사용 중지**를 켜고 재부팅해 비교 |
| 음악만 되고 통화가 안 됨 | `Bluetooth profiles`의 `HeadsetService` | 통화용 오디오 경로 확인 |

오프로드를 껐을 때 소리가 나면 무선 연결은 정상입니다. 이때는 vendor 쪽 오디오 경로를 봅니다.

**수동 시험**

- [ ] 페어링, 재부팅 후 자동 재연결
- [ ] 음악 30분 재생. 끊김, 영상과의 싱크, 음량 조절
- [ ] 이어폰 마이크로 녹음과 화상 통화
- [ ] Wi-Fi로 대용량 파일을 받으면서 재생
- [ ] 펜과 이어폰 동시 연결

### 5.5 USB-C 화면 출력

화면은 여러 단계를 거쳐 나옵니다. 어느 단계에서 끊겼는지 찾습니다.

| 단계 | 스크립트 항목 | 실패하면 |
| --- | --- | --- |
| 케이블·모니터 | (직접 확인) | DP 대체 모드를 지원하는 케이블인지, 순정에서 나오던 조합인지 확인 |
| USB-C 연결 | `Type-C ports`, `DP alternate mode` | USB-C 관련 모듈 확인 |
| 커널 화면 장치 | `DP connectors`, `DP link` | 화면 드라이버와 커널 모듈 확인 |
| Android 화면 | `Android display` | 화면 HAL과 SurfaceFlinger 확인 |
| 소리 | `DP audio` | 오디오 정책의 HDMI 출력 확인 |

Qualcomm 기기는 DP 전환을 표준 USB-C 노드에 표시하지 않을 수 있습니다 **[추정]**. 그러므로 `DP alternate mode`만 비어 있고 `DP link`가 PASS라면 문제가 아닙니다.

**수동 시험** (무선 ADB 사용)

- [ ] 1080p와 4K 모니터에서 화면 표시, 해상도와 주사율
- [ ] 화면 복제와 확장, 창 옮기기
- [ ] 모니터로 소리 출력
- [ ] 꽂고 빼기 10회, 연결한 채 재부팅과 절전 복귀
- [ ] USB-C 허브로 충전하면서 출력

### 5.6 절전과 복귀

**마지막에 합니다.** 앞의 드라이버가 하나라도 불안정하면 절전 실패 원인을 가려내기 어렵습니다. 시험할 때는 USB 케이블을 빼고, 처음에는 Terminal을 종료합니다. USB 연결과 실행 중인 VM은 절전을 막을 수 있습니다.

1. 배터리 상태를 기록합니다: `adb shell dumpsys battery`
2. 케이블을 빼고 화면을 끈 뒤 10분 → 1시간 → 8시간 순으로 둡니다.
3. 깨운 뒤 배터리를 다시 기록하고 검증 스크립트를 실행합니다.
4. 순정 ZUI에서도 같은 시험을 해 두면 비교할 수 있습니다. **플래시 전에** 해야 합니다.

| 증상 | 먼저 볼 곳 |
| --- | --- |
| 배터리가 순정보다 빨리 줄어듦 | `suspend_control.txt`에서 자주 깨우는 원인 |
| 절전 실패 횟수가 늘어남 | `suspend.txt`의 `last_failed_dev`(실패한 장치) |
| 깨어나지 않거나 재부팅됨 | 주변기기를 모두 떼고 반복. 하나씩 붙이며 원인을 좁힘 |
| 복귀 후 특정 장치만 멈춤 | 절전 전후의 `getevent.txt`와 `modules.txt` 비교 |

일반 `adb shell`에서는 `suspend.txt`의 횟수를 읽지 못할 수 있습니다. 그때는 `suspend_control.txt`와 배터리 감소량으로 판단합니다.

**수동 시험**

- [ ] 전원 버튼, 덮개, 키보드로 깨우기
- [ ] 주변기기 없이 → 키보드 → 펜 → 블루투스 → 화면 출력 순으로 하나씩 더해 각 10회
- [ ] 복귀 후 Wi-Fi, 터치, 소리, 카메라 확인
- [ ] 8시간 대기 동안 줄어든 배터리를 순정과 비교
- [ ] 마지막으로 Terminal을 켠 상태에서 반복

## 6. 고칠 때 지킬 원칙

- **SELinux를 끄지 않습니다.** 거부 기록은 `avc.txt`에서 찾고, 필요한 대상과 동작만 허용합니다. [`patches/tb710fu/`](../patches/tb710fu/)의 `.cil` 파일이 예시입니다.
- **서비스는 조건을 걸어 추가합니다.** [`qesdsys-host.rc`](../patches/tb710fu/qesdsys-host.rc)처럼 시스템과 vendor 지문이 모두 맞을 때만 실행합니다. 지문에는 빌드 번호가 들어가므로 이 태블릿의 값으로 확인합니다.
- **모듈은 같은 커널용만 씁니다.** 이름이 같아도 다른 커널용이면 부팅이 안 될 수 있습니다.
- **공장 시험 노드를 함부로 읽지 않습니다.** 일부 터치 드라이버의 `/proc`, `/sys` 노드는 읽기만 해도 자가 시험을 시작합니다. 스크립트도 이런 노드는 이름만 기록합니다.

### 멈춰야 할 때

- 기준선의 ZUI 버전이나 슬롯이 설치 조건과 다름
- 순정 전체 백업이 없거나 EDL 복구를 시험해 보지 않음
- 부팅이 반복해서 실패하거나 태블릿이 비정상적으로 뜨거움
- 설치 도구가 AVB, 파티션, 프로그래머 확인에서 멈춤. 우회하지 않음

## 7. 결과 기록

수동 시험까지 통과한 항목만 [`lenovo-tb710fu-12gb.toml`](../devices/lenovo-tb710fu-12gb.toml)에서 바꿉니다. 스크립트의 `PASS`만으로는 바꾸지 않습니다.

```toml
bluetooth_audio = { status = "observed", value = true, evidence = "2026-xx-xx, 빌드 R2: 음악 30분, 재연결, 통화 통과" }
```

실패도 결과입니다. 확인된 실패는 `value = false`와 증상을 적습니다. 바꾼 뒤에는 아래 명령으로 형식을 확인합니다. 없는 폴더를 넣었으므로 `No such file or directory`가 나오면 프로필은 정상입니다. 형식이 틀리면 `parse configuration`이나 `fact`가 들어간 오류가 나옵니다.

```sh
cargo run --locked -p gb-cli -- port test --offline \
  --device devices/lenovo-tb710fu-12gb.toml --artifact /nonexistent
```

## 8. 개인정보

캡처를 저장할 때 블루투스 주소는 마지막 두 묶음(`XX:XX:XX:XX:12:34`)만 남기고, 알려진 형식의 일련번호는 지웁니다. 하지만 **이어폰 이름, 모니터 이름, 앱 이름은 남을 수 있습니다.** `artifacts/`는 Git에서 제외돼 있습니다. 그대로 공개하지 말고 필요한 줄만 골라서 공유합니다.

## 참고

- [Lenovo PSREF: Yoga Tab 사양](https://psref.lenovo.com/syspool/Sys/PDF/Lenovo_Tablets/Yoga_Tab/Yoga_Tab_Spec.html) — 이 문서에는 TB710FU라는 모델명이 직접 나오지 않습니다. 칩, 화면, 제품명으로 맞춰 본 것입니다.
- [Android: 입력 장치 설정 파일](https://source.android.com/docs/core/interaction/input/input-device-configuration-files)
- [Android: getevent](https://source.android.com/docs/core/interaction/input/getevent)
- [AOSP `InputDevice.cpp`](https://android.googlesource.com/platform/frameworks/native/+/refs/heads/main/libs/input/InputDevice.cpp) — 설정 파일 검색 순서
- [설치 안내](../releases/alpha1/INSTALL.md) · [LTBox 안내](../releases/alpha1/LTBOX.md) · [알려진 문제](../releases/alpha1/KNOWN_ISSUES.md)
