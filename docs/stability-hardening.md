# TB710FU 12 GB 일상 안정성 시험

먼저 **변경 없는 Alpha 1 R2**에서 측정한다. R2에는 mmd의 zram 150% 설정과 순정 vendor의 80% 설정이 함께 있다. 어느 경로가 동작하는지, 실제로 앱이 일찍 종료되는지는 실측이 필요하다. [이미지 대조와 단계별 실험 패치](../patches/tb710fu/stability/README.md)는 배포본에 적용되지 않았다.

## 실행

호스트에 Bash, Python 3.8 이상, Android platform-tools가 필요하다. 태블릿에서 ADB를 승인하고 부팅을 마친 뒤 저장소 루트에서 실행한다. 여러 대가 연결돼 있으면 `-s SERIAL` 또는 `ANDROID_SERIAL`로 하나를 고른다. [측정 스크립트](../scripts/stability-soak-suite.sh)는 vendor 기기명 `TB710FU`를 확인하며 기기 설정·로그·화면·충전 제어를 바꾸지 않는다.

```sh
scripts/stability-soak-suite.sh --mode quick
scripts/stability-soak-suite.sh --mode suspend
scripts/stability-soak-suite.sh --mode soak --duration 14400 --interval 60
```

- **quick**은 2분간 기본 30초 간격으로 시작·끝을 포함해 5회 수집한다. **soak**은 기본 4시간, 최대 24시간이다. 시간 인수는 초 단위다. 한 번에 최대 10,000개 간격이며 느린 수집으로 놓친 시점은 건너뛴다. 부하는 사용자가 직접 만든다.
- **suspend**는 전후 두 번만 수집한다. 먼저 Wi-Fi와 Bluetooth 오디오 또는 HID를 연결하고 입력이 되는지 확인한다. 안내가 나오면 USB를 뽑고 직접 화면을 꺼 10~15분 둔다. 깨운 뒤 잠금을 풀고 **터치·키보드·펜 → BT 오디오/HID → Wi-Fi 웹 열기**를 확인한다. 같은 ADB 연결을 복구하고 세 결과를 `y y y`처럼 입력한다. 실패는 `n`, 미시험은 `?`다. 빈 줄은 전부 미시험이다. 대기 중에는 ADB를 호출하지 않는다.
- 태블릿 단독, 키보드 장착, 펜 부착, 급전 조건을 한 번에 하나씩 바꿔 반복한다. 다른 진단 도구의 폴링도 멈춘다. USB를 다시 꽂고 읽은 전류는 절전 중 전류를 나타내지 않는다.

## 장시간 비교

1. 밝기·실내 온도·충전기·시작 잔량을 맞춘다. 펜을 떼고 유선 급전을 시작한 뒤, 펜 부착 → 분리 → 재부착 시각과 태블릿·펜의 실제 잔량 표시를 기록한다. USB 포트를 충전기에 써야 하면 사전에 연결한 무선 ADB를 사용한다. `wls_tx` 가시성이나 전류 부호 하나만으로 충전 성공을 판정하지 않는다.
2. 같은 앱과 탭을 열고 동영상, Wi-Fi 전송, BT 오디오, 필기, 앱 전환을 반복한다. VM 없음 → R2 Terminal 2 GiB 순으로 비교한다. 4 GiB는 별도 지원 빌드에서 게스트 메모리를 확인한 경우에만 추가한다. Terminal 메뉴값만으로 구분하지 않는다. 정상 종료 후 자원 반환을 기다린다.
3. 부하를 줄이고 냉각 단계·CPU 주파수 상한·앱 반응이 회복되는지 확인한다. 충전 경고, 비정상 과열, 반복 재부팅이 보이면 시험을 중단한다. 새 OOM·ANR·강제 종료, 입력 소실, 재연결 실패가 발생하면 시각과 직전 동작을 기록한다. 동일 조건에서 반복한 뒤에만 [초안 01과 02](../patches/tb710fu/stability/README.md)를 순서대로 비교한다.

## 결과 읽기

`artifacts/stability-soak/<UTC 시각>/`에 저장한다. `--out DIR`로 상위 경로를 바꿀 수 있다. 각 TSV의 `sample` 번호를 맞춰 본다. `NA`나 빈 표는 접근 제한·미노출·미수집을 뜻한다.

| 파일 | 확인할 항목 |
| --- | --- |
| `summary.txt`, `samples.tsv` | `MemAvailable`·swap은 KiB, zram0 논리/압축/실사용량은 바이트, PSI `avg10`은 10초 평균 비율, `total`은 누적 µs다. `oom_kill_delta`는 커널 카운터 차이다. `crosvm_seen`은 셸에 보인 프로세스 수다. |
| `properties.tsv` | mmd 플래그·설정 완료, lmkd·열·배터리 서비스, LMKD·Dalvik 실제 속성. 속성이 생략되면 내장 기본값을 추측하지 않는다. |
| `thermal.tsv`, `power.tsv` | zone별 원값, cooling device 현재/최대 단계, CPU 정책 현재/최대 kHz를 본다. 표준 전원 노드의 `current_now/voltage_now`는 µA/µV, 배터리 API 전압은 mV다. 온도는 원값으로 남긴다. 펜·wls_tx·유선 전원은 별개 열이다. |
| `suspend_stats.tsv`, `pm_trace.tsv`, `wakeup_sources.tsv`, `inputs.tsv` | 0은 절전 전, 1은 복귀 후다. `deep_sleep=OBSERVED`는 같은 부팅에서 성공 증가, 실패 증가 0, 새 커널 deep 진입·종료 쌍을 모두 요구한다. `DEEP_SELECTED_ONLY`는 모드 선택과 성공 카운터만 확인한 경우다. `clean_wake=PASS`에는 입력 목록 보존, Wi-Fi 연결·BT 활성, 수동 검사 세 항목 통과도 필요하다. SoC 내부 전력 상태와 체류 시간은 별도 계측 대상이다. |

로그 수치는 표본당 최근 5,000줄에서 이전 표본과 겹치는 부분을 제외한 **관측 행 수**다. 초기 로그는 기준선이다. `log_gaps`, `log_unavailable`, `log_clock_reset`이 있으면 누락 가능성이 있다. fatal·AVC 한 사건에 여러 행이 생길 수 있고, `tombstones_files`·`anr_files`는 그 순간 보이는 파일 수다. 원문 로그·SSID·BT 주소·시리얼은 저장하지 않는다.

종료 코드 0은 수집 완료다. 장시간 안정성 인증을 뜻하지 않는다. 2는 `REVIEW` 또는 `INCONCLUSIVE`이며 원인과 누락된 열을 확인한다. 잘못된 인수도 2로 종료한다. 1은 장치 선택·전송 오류나 재부팅 등으로 인한 중단, 130은 사용자 중단이다. 이미 기록한 표본은 유지된다.
