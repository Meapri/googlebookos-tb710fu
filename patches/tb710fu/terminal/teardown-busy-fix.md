# Terminal 강제 종료 직후 재실행

**상태는 호스트에서 검증한 수정 후보입니다.** R2 릴리스에는 적용되지 않았고, 실제 기기의 실패 로그와 대조하거나 부팅한 적은 없습니다.

## 경합 지점

- [수명주기 모델](lifecycle-ownership-model.json)에서 Java의 `STOPPED`는 바인더 예외에도 나옵니다. R2의 `drivers/virt/gunyah/vm_mgr.c` 741–805행에서 마지막 참조가 사라지면 `_gh_vm_put`이 `gh_vm_free`를 예약합니다. 이 작업이 정지·리셋·메모리 회수와 VMID 반환을 거쳐 윈도 핀을 풀고 마지막으로 풀 바인딩을 해제합니다. 앱 종료 시각과 슬롯 반환 시각이 다릅니다.
- 이 사이 새 VM이 [바인딩](../kernel/gb-ram-pool.c#L186)을 요청하면 다른 `gb_bound_vm` 때문에 `EBUSY`가 납니다. 기존 VM이 페이지를 쓰기 전에는 가용량이 가득 차도 슬롯은 점유 중입니다. 반대로 해제 직후에도 `SERVED → RELEASED → AVAIL` 전환과 실제 free 콜백이 남으면 2042 MiB에 필요한 2 MiB 페이지 1,021개가 부족해 `ENOSPC`가 납니다. R2는 한 번 수거를 시도하고 후속 작업을 1초 뒤로 예약합니다.
- [공유 드라이버](../kernel/gb-runtime-share.c#L346)의 `NO_STATE` 위반과 [다른 VM의 윈도 핀](../kernel/gb-runtime-share.c#L61)도 `EBUSY`를 냅니다. 정상 경로에서는 핀 해제가 풀 해제보다 먼저라 새 바인딩 성공 뒤 이전 핀이 남을 수 없습니다. RM의 busy 응답과 장치 중복 등록 오류도 별도입니다. 어느 경로가 현장 오류였는지는 실기기 로그가 필요합니다.

## 수정 범위

1. [어댑터](../../../crates/gb-boot-logger/examples/crosvm_runtime_adapter.rs#L436)의 정확한 `crosvm_debian` 전용 [실행 전 훅](../../../crates/gb-boot-logger/examples/support/host_image_probe.rs#L284)에서 GPU 진단 활성 여부와 무관하게 [슬롯을 확인](../../../crates/gb-boot-logger/examples/support/terminal_teardown.rs)합니다. GPU 회귀 테스트가 고정한 어댑터 본문 해시를 유지했습니다. 비어 있으면 한 번 조회하고 즉시 기존 `exec`로 진행합니다. 바쁠 때만 8–127 ms 간격에 지터를 적용합니다. 단조 시계 기준 기본 5초, `GB_TERMINAL_TEARDOWN_MS`는 0–10,000 ms, 최대 192회 재시도입니다. 시간 초과·조회 신뢰 상실·실제 용량 부족은 각각 `timeout`, `query_failed`, `insufficient_pool`로 기록하고 실행 전 125로 종료합니다.
2. [커널 초안](../kernel/draft-gunyah-teardown-drain.patch)의 읽기 전용 `GHSM_CHECK_RAM_POOL`(`0x471a`)은 바인딩과 기본 창 가용량을 함께 확인합니다. 해제 즉시 수거 작업을 예약하고, 바인딩 중에는 소유자 사망만으로 페이지를 포기하지 않습니다. 조회 뒤 새 경합은 실제 창 크기로 바인딩할 때 최대 2초간 처리합니다. 대기 중 공유·상태·바인딩 잠금을 모두 풀고 새 VM 파일 참조만 유지합니다. 깨어나면 소유 mm, VM 상태와 바인딩을 다시 확인하며 마감은 연장하지 않습니다. 이미 성공한 바인딩, 핀, 펌웨어 작업은 재시도하지 않습니다.
3. 기존 4 GiB 초안만 있으면 `0xc0204719`의 수치로 일시적인 부족만 감지합니다. 메모리 결정은 대기보다 앞서므로 회수 중에는 기존 정책대로 2 GiB가 선택될 수 있습니다. 순정 R2나 첫 조회가 허용되지 않은 기기는 기존 실행 경로를 유지합니다. **점유 감지까지 보장하려면 어댑터와 커널을 함께 갱신해야 합니다.** 커널은 프로필 이름을 받지 않아 같은 2042 MiB 이상 창을 쓰는 진단 VM에도 바인딩 대기가 적용됩니다. 506 MiB 창과 기존 바인딩 조회는 제외합니다.

## 검증과 기기 재현

R2 `kernel-source.tar.gz`(SHA-256 `d943b26a34867b148febafa1f17e7e798b7aef82022a9119fca4e50dc9222357`)에서 단독 및 4 GiB 초안과 양쪽 적용 순서를 검사하고 역적용 후 네 파일의 원본 해시를 대조했습니다. ARM64 GKI에서 두 구성의 풀·공유 오브젝트를 컴파일했습니다. Linux에서 아래 명령은 실제 패치로 만든 C 모델과 기존 회수 조건·동시 공유 테스트를 실행합니다. 스케줄러와 펌웨어는 모델로 대체합니다.

```sh
GB_TEARDOWN_SANITIZE=1 cargo test --locked -p gb-boot-logger --test terminal_kernel_drain -- --nocapture
cargo test --locked -p gb-boot-logger --test terminal_teardown_drain
```

1. 테스트 기기에서 저장할 작업을 닫고 두 변경이 들어간 빌드로 Debian을 시작합니다. 별도 콘솔에서 `adb logcat -b system -v threadtime 'GB-RUNTIME:I' '*:S'`를 관찰합니다. 게스트 안에서 `cat /proc/sys/kernel/random/boot_id`와 `free -m`을 확인합니다.
2. 아래 명령으로 현재 Android 사용자의 앱을 강제 종료하고 지연 없이 다시 엽니다. 매번 게스트 명령이 성공하고 부팅 ID가 바뀐 뒤 다음 회차로 넘어갑니다. 2 GiB에서 30회, 4 GiB 전체 구성이 있으면 그 구성에서도 30회 진행합니다.

```sh
adb shell 'u=$(am get-current-user) && p=com.android.virtualization.terminal && am force-stop --user "$u" "$p" && am start -W --user "$u" -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p "$p"'
```

3. 재시작 성공 수와 전체 횟수, `teardown_drain=drained`의 대기 시간, 실제 메모리 크기를 기록합니다. 커널 로그 접근이 가능하면 `gb-ram-pool-v1: release`와 회수 실패도 대조합니다. 정상 회차의 busy·시간 초과·중복 VM은 0건이어야 합니다. 한 건이라도 실패하면 재시작을 멈추고 해당 회차의 시각과 오류만 보존합니다. argv와 인증 정보는 수집하지 않습니다.
