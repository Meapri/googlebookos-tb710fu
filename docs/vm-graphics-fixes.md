# VM 그래픽 수정안: 창 크기 변경, 버퍼 회수, 화면 복귀

TB710FU의 리눅스 VM에서 Vulkan 창의 크기를 바꾸거나 화면을 껐다 켤 때 생기는 문제의 원인과, 이를 고치는 virglrenderer 패치 초안 4개와 Vulkan-Tools 진단 도구를 설명합니다.

> **지금 상태: 태블릿에서 실행한 것은 없습니다.** 네 초안은 호스트에서 모의 GPU와 llvmpipe로 시험했습니다. 기본 시험은 `python3 tests/virglrenderer_drafts/run_tests.py`로 실행합니다. Android용 `libvirglrenderer.so`도 아직 링크하지 않았습니다. 무엇을 확인했고 무엇이 남았는지는 [6장](#6-확인한-것과-확인하지-않은-것)에 있습니다.

## 1. 요약

가장 큰 문제는 **창 하나의 버퍼가 거부되면 VM 화면 전체가 멈춘다**는 것입니다. 크기 변경, 버퍼 부족, 화면 복귀는 모두 이 상황을 일으키는 계기입니다.

| # | 원인 | 사용자가 보는 증상 | 고치는 초안 |
| --- | --- | --- | --- |
| [3.1](#31-크기를-바꾸면-linear-표시가-사라진다) | 크기 변경 뒤 게스트가 LINEAR 버퍼를 `INVALID`로 표시함 | 크기를 바꾼 창이 거부됨 | 초안 1 (게스트 쪽 기존 패치가 우선) |
| [3.2](#32-버퍼-하나가-거부되면-화면-전체가-멈춘다) | 거부 하나가 컴포지터 컨텍스트를 영구 오류로 만듦 | 모든 창이 멈춤 | 초안 2(읽기), 초안 3(가져오기) |
| [3.3](#33-스왑체인이-겹치면-슬롯과-바이트-한도에-걸린다) | 이전 스왑체인과 새 스왑체인이 겹쳐 16칸 또는 512MiB를 넘음 | 빠른 크기 변경 중 멈춤 | 초안 3 |
| [3.4](#34-격리된-버퍼를-회수하지-않는다) | 복사가 끝나기 전에 닫힌 버퍼를 영원히 붙잡아 둠 | 크기 변경을 반복하면 결국 거부됨 | 초안 2 |
| [3.5](#35-잠깐의-실패를-영구-실패로-기록한다) | 2초 지연이나 `EINTR` 한 번으로 버퍼를 영구 실패 처리함 | 화면을 켠 뒤 멈춘 채로 남음 | 초안 2 |
| [4.4](#44-초안-4로-절전-후-gl-컨텍스트-복구) | 절전 중 GL 컨텍스트를 잃거나 손상된 컨텍스트를 계속 사용함 | 복귀해도 화면이 까맣거나 멈춤 | 초안 4 |

`AHardwareBuffer`를 다시 가져올 때 크기나 형식이 어긋나는 문제는 **찾지 못했습니다**. 근거는 [3.6](#36-ahardwarebuffer-재가져오기-불일치는-찾지-못했다)에 있습니다.

다음 순서로 적용합니다.

1. 초안 네 개를 순서대로 모두 적용하되, 초안 1의 환경 변수는 끈 채로 둡니다.
2. `INVALID` 문제는 게스트의 `guest-wayland-explicit-feedback` 패치로 먼저 고칩니다.
3. 그 패치를 쓸 수 없는 프로그램이 남으면 초안 1의 변수를 켭니다.

### 파일

| 초안 | 패치 | 켜는 방법 |
| --- | --- | --- |
| 1. LINEAR 배치를 호스트가 증명 | [`draft-resize-linear-preservation.patch`](../patches/tb710fu/virglrenderer/draft-resize-linear-preservation.patch) | `GB_ANDROID_IMAGE_LINEAR_PROOF_V1=venus-dedicated-linear-v1` (기본 꺼짐) |
| 2. 회수와 복구 | [`draft-bridge-reclaim-and-recovery.patch`](../patches/tb710fu/virglrenderer/draft-bridge-reclaim-and-recovery.patch) | 새 변수 없음. 기존 브리지를 켜면 적용됨 |
| 3. 거부의 영향을 창 하나로 제한 | [`draft-import-refusal-containment.patch`](../patches/tb710fu/virglrenderer/draft-import-refusal-containment.patch) | 새 변수 없음. 기존 브리지를 켜면 적용됨 |
| 4. 절전 후 EGL 컨텍스트와 브리지 복구 | [`draft-suspend-context-recovery.patch`](../patches/tb710fu/virglrenderer/draft-suspend-context-recovery.patch) | 기존 브리지와 내부 surfaceless GLES 경로 |
| 게스트 진단 | [`draft-rapid-resize-resume-diagnostic.patch`](../patches/tb710fu/vulkan-tools/draft-rapid-resize-resume-diagnostic.patch) | `GB_VKCUBE_OWNED_RAPID_RESUME_V1=owned-rapid-resume-v1` |

각 패치 옆의 같은 이름 `.json`에는 적용 전후 해시, 한계, 확인 범위가 있습니다. 기존 패치와 헤더는 하나도 바꾸지 않았습니다.

## 2. 화면이 나오는 경로

```text
게스트 앱 (Venus Vulkan)
   │  스왑체인 이미지 = LINEAR dma-buf
   ▼
게스트 컴포지터 (virgl OpenGL)
   │  PIPE_RESOURCE_SET_TYPE: 크기, stride, modifier를 알려 줌
   ▼
호스트 vrend  ── vrend_renderer_pipe_resource_set_type()
   ▼
브리지  ── gb_android_image_create()     dma-buf를 Vulkan으로 가져오고 AHardwareBuffer를 새로 만듦
        ── gb_android_image_refresh()    컴포지터가 읽을 때마다 GPU로 복사
   ▼
AHardwareBuffer → EGLImage → GL 텍스처 → 화면
```

브리지는 `GB_ANDROID_IMAGE_BRIDGE_V1=diagnostic-linear-v1`일 때만 동작합니다. 이 값은 [crosvm 어댑터](../crates/gb-boot-logger/examples/crosvm_runtime_adapter.rs)의 `configure_image_bridge()`가 설정합니다.

### 패치 스택

이 저장소는 설치한 렌더러의 버전을 D91, D92, D93으로 부릅니다. 아래 줄 번호는 따로 적지 않으면 **D93까지 적용한 소스** 기준입니다.

```text
android-image-bridge → layout-diagnostics → opaque-formats
   → swapchain-budget (D91) ──→ quarantine-reaper      설치 안 됨. D93에는 적용되지 않음
   → state-diagnostics (D92)
   → backing-budget (D93)   ← 기존 기록상 설치 버전
        ├─→ native-import-transactional-staging        설치 안 됨. 초안 3과 목적이 겹치는 다른 방법
        └─→ 초안 1 → 초안 2 → 초안 3 → 초안 4
```

- `android-image-quarantine-reaper.patch`는 D91용입니다. D93에 적용하면 7개 중 1개 조각이 실패합니다. 초안 2가 이 역할을 대신합니다.
- 초안 2는 초안 1 없이 D93에 바로 적용할 수 있습니다.
- `native-import-transactional-staging`과 초안 3은 함께 쓰도록 만들지 않았습니다. 둘 중 하나만 고르세요.

## 3. 원인

### 3.1 크기를 바꾸면 LINEAR 표시가 사라진다

```text
창 크기 변경
 → 컴포지터가 창별 dmabuf feedback에 INVALID만 제공
 → Mesa가 INVALID를 버려 modifier 목록이 비게 됨        wsi_common_wayland.c:366
 → 빈 목록이면 modifier 목록 수를 0으로 설정            wsi_common_wayland.c:3014-3026
 → 옛 방식으로 전환 (scanout = true)                    wsi_common_drm.c:512-514
 → Venus는 이미지를 실제로는 LINEAR로 만듦              vn_wsi.c:112-141
 → 그런데 컴포지터에는 INVALID라고 알림                 wsi_common_drm.c:742
 → 호스트가 거부: refused=4 (GB_LAYOUT_MODIFIER)        gb_android_image_bridge.h:318-324
```

메모리 배치는 그대로 LINEAR이고 **표시만 사라진 것**입니다. 이 저장소에는 같은 증상이 이미 기록되어 있습니다. `patches/tb710fu/mesa/guest-wayland-explicit-feedback.json`의 `observed_failure`를 보면 창을 1280x688(stride 5120)로 키운 뒤 modifier가 `72057594037927935`(INVALID)가 되었고, 원래 크기로 되돌려도 INVALID로 남았습니다.

`INVALID`를 무조건 LINEAR로 취급하면 안 됩니다. 타일 배치 버퍼까지 LINEAR로 읽어 화면이 깨질 수 있고, "INVALID는 LINEAR로 취급하지 않는다"는 이 저장소의 정책에도 어긋납니다.

### 3.2 버퍼 하나가 거부되면 화면 전체가 멈춘다

```text
브리지가 버퍼 하나를 거부
 → set_type이 EINVAL 반환                               vrend_renderer.c:12461-12466
 → 디코더가 vrend_report_buffer_error() 호출            vrend_decode.c:1949-1950
 → ctx->in_error = true                                 vrend_renderer.c:1106-1113
 → 이 값을 false로 되돌리는 코드가 없음
 → draw_vbo는 아무것도 그리지 않고 0을 반환             vrend_renderer.c:5552
 → 컴포지터가 그리는 모든 창이 멈춤
```

읽기 실패도 결과가 같습니다. `gb_android_resource_read()`가 `vrend_report_context_error()`를 직접 부릅니다(`vrend_renderer.c:846`). 게스트 컴포지터는 창 전체를 컨텍스트 하나로 그리기 때문에, 앱 하나의 문제가 화면 전체로 번집니다.

오류 상태의 컨텍스트는 객체 삭제 명령도 무시합니다. 그래서 이미 가져온 버퍼의 슬롯과 fd도 반환되지 않습니다. PC 시험에서 D93은 `INVALID` 버퍼 하나를 받은 뒤 모든 창을 닫아도 슬롯 1개와 fd 1개가 남았습니다.

### 3.3 스왑체인이 겹치면 슬롯과 바이트 한도에 걸린다

크기를 바꾸는 동안에는 이전 이미지와 새 이미지가 함께 살아 있습니다. 한도는 두 가지입니다.

| 한도 | 위치 | 실제 여유 |
| --- | --- | --- |
| 이미지 16개 (`GB_IMAGE_SLOTS`) | `gb_android_image_bridge.h:30` | 이미지 4개짜리 스왑체인 4세대 |
| 512MiB (`GB_IMAGE_BACKING_LIMIT`) | `gb_android_image_bridge.h:31` | 3200x2000 전체 화면이면 약 10개, 곧 2.5세대 |

바이트 한도가 더 빨리 차는 이유는 가져올 때마다 AHardwareBuffer용으로 32MiB를 먼저 예약하기 때문입니다(`gb_android_image_bridge.h:327`). 다음은 stride 여백이 없고 AHB 크기가 원본과 같다고 가정한 계산입니다.

```text
원본 1장 = 3200 × 2000 × 4            = 25.6 MB
확정된 이미지 1개 = 원본 + AHB        ≈ 51.2 MB
새 이미지에 필요한 여유 = 원본 + 32MiB = 59.2 MB
9개를 확정한 상태: 9 × 51.2 + 59.2    = 520 MB  ≤ 536.9 MB (512MiB)  → 10번째 허용
10개를 확정한 상태: 10 × 51.2 + 59.2  = 571 MB  >  536.9 MB          → 11번째 거부
```

한도 자체는 메모리를 보호하는 장치이므로 초안에서 늘리지 않았습니다. 문제는 한도에 걸렸을 때 기다리지 않고 3.2의 영구 오류로 끝난다는 점입니다.

### 3.4 격리된 버퍼를 회수하지 않는다

GPU가 아직 쓰고 있는 메모리는 해제할 수 없으므로, 복사가 끝나지 않은 버퍼를 닫으면 D93은 이를 격리합니다. 그런데 **격리한 포인터를 어디에도 저장하지 않고 그냥 반환합니다**(`gb_android_image_destroy`, `gb_android_image_bridge.h:256-264`). 1밀리초 뒤에 복사가 끝나도 회수할 방법이 없습니다.

```text
크기 변경 1회마다 격리 1개 발생 → 슬롯 1개 영구 손실 → 16개가 모두 차면 새 버퍼를 전부 거부
```

격리 1개는 fd, AHardwareBuffer, VkDevice도 함께 붙잡습니다. 같은 뿌리의 문제가 두 가지 더 있습니다.

- **장치를 잃은 버퍼도 영원히 격리합니다.** Vulkan 명세의 "Lost Device" 절은 자원이 아직 사용 중인지 판단할 때 `VK_ERROR_DEVICE_LOST`를 `VK_SUCCESS`와 같게 봅니다. D93과 D91용 reaper는 모두 `VK_SUCCESS`만 인정합니다.
- **제출하기 전에 `pending = true`로 바꿉니다**(`:489-491`). 메모리 부족으로 제출이 실패하면 fence는 영원히 신호를 받지 못하고, 이 버퍼는 회수할 수 없게 됩니다.

### 3.5 잠깐의 실패를 영구 실패로 기록한다

`gb_android_image_refresh()`(`gb_android_image_bridge.h:452-500`)는 어떤 이유로든 실패하면 `failed = true`로 바꾸고 다시 시도하지 않습니다(`:499`).

| 상황 | 위치 | 실제로는 |
| --- | --- | --- |
| `poll()`이 신호를 받아 `EINTR`로 끝남 | `:461-465` | 바로 다시 시도하면 됨 |
| 앱의 그리기가 2초 넘게 걸림 | `:462` | 조금 뒤 완료됨 |
| 복사 fence가 2초 안에 끝나지 않음 | `:492` | 화면을 켜고 GPU가 깨어나면 완료됨 |

화면을 끄거나 VM이 잠시 멈추면 두 번째와 세 번째가 일어날 수 있습니다. 그러면 버퍼는 영구 실패가 되고, 다음 읽기에서 3.2의 경로로 화면 전체가 멈춥니다. **화면 복귀 문제의 가장 유력한 원인**이지만, 태블릿의 복귀 로그로 확인한 것은 아닙니다.

### 3.6 AHardwareBuffer 재가져오기 불일치는 찾지 못했다

- 가져올 때마다 AHardwareBuffer를 새로 할당하므로 이전 크기의 버퍼를 다시 쓰지 않습니다.
- 할당한 뒤 너비, 높이, 형식, 용도, stride를 `describe` 결과와 비교하고, 다르면 거부합니다(`gb_android_image_bridge.h:423`).

관련된 빈틈은 하나입니다. 이미 형식이 정해진 리소스에 `set_type`이 다시 오면 값이 달라도 조용히 0을 반환합니다(`vrend_renderer.c:12398-12400`). 게스트가 같은 리소스 번호를 다른 크기로 다시 정의한다는 증거는 없고, `native-import-transactional-staging`의 시험이 이 동작을 기대하므로 초안에서 바꾸지 않았습니다.

## 4. 수정 내용

아래 diff는 핵심만 줄인 것입니다. 적용할 때는 반드시 패치 파일을 사용하세요.

### 4.1 초안 1: 표시 대신 호스트 드라이버의 답을 믿는다

버퍼를 만든 호스트 드라이버에 실제 배치를 묻고, 그 결과를 버퍼와 함께 전달합니다.

```text
vkCreateImage     modifier가 LINEAR 하나뿐인 이미지면 드라이버에 배치를 조회해 이미지에 기록
vkAllocateMemory  그 이미지 전용(dedicated) 메모리면 기록을 메모리로 복사. 외부에서 가져온 메모리는 제외
blob 내보내기     dma-buf의 vulkan_info.linear에 담아 전달
set_type          INVALID이고 크기·stride·offset이 모두 일치할 때만 LINEAR로 바꿈
```

`src/venus/vkr_image.c`:

```diff
+   if (vk->GetImageDrmFormatModifierPropertiesEXT(device, image, &props) != VK_SUCCESS ||
+       props.drmFormatModifier != 0 /* DRM_FORMAT_MOD_LINEAR */)
+      return;
+   ...
+   vk->GetImageSubresourceLayout(device, image, &plane, &layout);
+   ...
+   img->linear = (struct virgl_resource_linear_layout){
+      .proven = true, .width = ..., .height = ..., .row_pitch = ..., .offset = ...,
+   };
```

`src/vrend_renderer.c`:

```diff
+static uint64_t gb_android_effective_modifier(const struct virgl_resource *res,
+   const struct vrend_renderer_resource_set_type_args *args)
+{
+   const struct virgl_resource_linear_layout *linear=&res->vulkan_info.linear;
+   if (args->modifier==DRM_FORMAT_MOD_INVALID && linear->proven && args->plane_count==1 &&
+       args->width==linear->width && args->height==linear->height &&
+       args->plane_strides[0]==linear->row_pitch && args->plane_offsets[0]==linear->offset)
+      return 0; /* DRM_FORMAT_MOD_LINEAR */
+   return args->modifier;
+}
```

게스트가 보낸 값은 증명으로 쓰지 않습니다. 증명이 없거나 값이 하나라도 다르면 지금처럼 거부합니다.

**제한:** 호스트가 메모리를 할당하는 `GB_VENUS_GUEST_VRAM_V1=host`에서만 동작합니다. 현재 private Venus 프로필은 이 값을 씁니다. 게스트 VRAM을 쓰면 메모리가 가져오기로 들어와 증명이 생기지 않습니다.

### 4.2 초안 2: 끝난 버퍼는 회수하고 잠깐의 실패는 다시 시도한다

`src/gb_android_image_bridge.h`, 회수:

```diff
+/* ... VK_ERROR_DEVICE_LOST equal to VK_SUCCESS. */
+static bool gb_image_retired(struct gb_android_image *g, VkResult *status)
+{
+   *status=VK_NOT_READY;
+   if (!g->GetFenceStatus || !g->device || !g->fence) return false;
+   *status=g->GetFenceStatus(g->device,g->fence);
+   return *status==VK_SUCCESS || *status==VK_ERROR_DEVICE_LOST;
+}
```

- 격리한 버퍼를 연결 리스트에 보관합니다. 새 버퍼를 받기 직전과 버퍼를 닫을 때마다 `gb_android_image_reap()`이 fence를 한 번씩 확인하고, 끝난 것만 해제합니다. 기다리지 않습니다.
- 리스트 전체를 잠금 안에서 떼어 낸 뒤 잠금 밖에서 처리합니다. 그래서 두 스레드가 동시에 불러도 같은 버퍼를 두 번 해제하지 않고, 잠금을 잡은 채 드라이버를 부르지도 않습니다.
- 끝났다는 증거가 없으면 계속 격리합니다. 사용 중인 메모리를 해제하는 일은 없습니다.

같은 파일, 제출:

```diff
+   result=g->QueueSubmit(g->queue,1,&submit,g->fence);
+   if (result==VK_ERROR_OUT_OF_HOST_MEMORY || result==VK_ERROR_OUT_OF_DEVICE_MEMORY) {stage="submit";goto vulkan_failed;}
    g->pending=true;
    ...
-   GB_VK("submit",g->QueueSubmit(g->queue,1,&submit,g->fence));
```

바뀐 `gb_android_image_refresh()`의 동작:

| 상황 | D93 | 초안 2 |
| --- | --- | --- |
| `EINTR` | 영구 실패 | 남은 시간 안에서 다시 시도 |
| 앱의 그리기가 늦음 | 영구 실패 | 마지막으로 완성된 화면을 사용. 한 번 2초를 기다린 뒤에는 앱이 따라잡을 때까지 기다리지 않고 확인만 함 |
| 복사가 늦음 (화면 꺼짐 등) | 영구 실패 | 이번 그리기만 건너뛰고 다음에 fence를 다시 확인 |
| 메모리 부족 | 영구 실패 | 다음에 다시 시도 |
| 장치를 잃음 | 영구 실패, 회수 불가 | 영구 실패지만 회수 가능. 앱이 새 버퍼를 보내면 복구 |

`src/vrend_renderer.c`와 `src/vrend_decode.c`, 읽기 실패를 화면 전체로 번지지 않게 함:

```diff
-   gb_android_renderer_failure("resource_read_failed",res->id,EIO,ctx->sub!=NULL,switched);
-   vrend_report_context_error(ctx,VIRGL_ERROR_CTX_ILLEGAL_RESOURCE,res->id);
-   return EIO;
+   gb_android_renderer_failure("resource_read_skipped",res->id,EAGAIN,ctx->sub!=NULL,switched);
+   return EAGAIN;
```

```diff
+      /* A bridged client buffer had nothing safe to read. Skip this command and
+       * keep the ones for every other surface. */
+      if (ret == EAGAIN)
+         continue;
```

### 4.3 초안 3: 거부는 그 창에서 끝낸다

D93은 이미지를 가져오지 못하면 리소스 자체를 만들지 않습니다. 하지만 게스트는 리소스가 있다고 믿고 다음 명령을 보내므로 오류가 이어집니다. 초안 3은 **리소스를 항상 만들고, 이미지는 나중에 붙입니다.**

```text
set_type → 빈 텍스처로 리소스 생성 → 바로 가져오기 시도
             ├─ 성공              평소처럼 표시
             ├─ 자리 없음(EAGAIN) fd를 보관하고, 다른 이미지가 해제되면 다시 시도
             └─ 영구 거부(EINVAL) fd를 닫음. 그 창만 보이지 않음
```

`src/gb_android_image_bridge.h`:

```diff
+static bool gb_android_bridge_admit(struct gb_android_bridge *b)
+{
+   if (b->image) return true;
+   if (b->fd<0) return false;
+   gb_android_image_reap();
+   if (b->tried && b->epoch==atomic_load(&gb_image_epoch)) return false;
+   b->image=gb_android_image_create(b->width,b->height,b->fourcc,b->modifier,b->planes,b->fd,b->stride,b->offset);
+   bool retry=!b->image && errno==EAGAIN;
+   b->tried=true;b->epoch=atomic_load(&gb_image_epoch);
+   if (!retry) {close(b->fd);b->fd=-1;}
+   return b->image!=NULL;
+}
```

- `gb_image_epoch`는 완성된 이미지가 해제될 때만 커집니다. 한도가 찬 상태에서 매 프레임 드라이버를 다시 부르지 않게 하는 장치입니다.
- 텍스처 이름은 바뀌지 않습니다. 샘플러 뷰가 이름을 이미 복사해 갔을 수 있어서, `gb_android_attach_image()`(`vrend_renderer.c:840`, 초안 적용 후)가 같은 이름에 저장 공간만 붙입니다.
- 슬롯과 바이트 한도는 그대로입니다.

**주의:** 영구 거부된 창은 오류 없이 보이지 않게 됩니다. 앱도 이 사실을 알 수 없으므로 **앱의 종료 코드만으로 성공을 판단하면 안 됩니다.** 5장의 절차는 화면과 호스트 로그를 함께 확인합니다.

### 4.4 초안 4로 절전 후 GL 컨텍스트 복구

기존 브리지를 쓰는 내부 surfaceless GLES 경로에서만 동작합니다. 패치 순서는 D93, 초안 1, 2, 3, 4입니다. 새 환경 변수는 없습니다.

1. **손실을 알아냅니다.** 명령 묶음을 받으면 캐시된 컨텍스트도 검사합니다. 바인딩만 풀렸다면 먼저 원래 컨텍스트를 다시 연결합니다. `eglMakeCurrent`나 네이티브 이미지 생성에서 `EGL_CONTEXT_LOST` 또는 `EGL_BAD_CONTEXT`가 발생하거나, 현재 컨텍스트에서 `GL_VERSION`을 읽지 못하거나, KHR 리셋 상태나 `GL_CONTEXT_LOST`가 감지되면 복구를 시작합니다. 실패한 바인딩을 성공으로 기록하지 않습니다.
2. **오래된 이미지를 무효화합니다.** 모든 브리지 리소스의 EGLImage를 한 번씩 해제합니다. 사용 중이던 dma-buf의 소유 fd를 다시 가져올 수 있도록 보관합니다. 완료되지 않은 Vulkan 복사가 있으면 그 슬롯과 바이트를 계속 계산합니다. fence에서 완료나 장치 손실이 확인되어야 같은 버퍼를 다시 가져옵니다. 대기 중 창이 닫히면 초안 2의 격리 경로로 넘깁니다.
3. **컨텍스트와 객체를 다시 만듭니다.** 새 루트 컨텍스트와 이를 공유하는 하위 컨텍스트를 모두 만들고 연결을 확인한 뒤 교체합니다. 중간에 실패하면 임시 컨텍스트를 폐기하고 다음 제출에서 다시 시도합니다. GL 이름과 프로그램 캐시를 버리고 셰이더, 프레임버퍼, 샘플러, 정점 배열과 바인딩을 복원합니다. 브리지 이미지는 다음 읽기에서 다시 가져옵니다. 이미 처리한 게스트 명령은 재실행하지 않습니다.
4. **복원 가능한 데이터만 사용합니다.** 전체를 한 번에 올린 2D 텍스처는 유효한 게스트 iovec에서 다시 읽습니다. 정점·인덱스·상수 버퍼의 업로드 사본은 버퍼당 최대 256KiB, 전체 최대 4MiB입니다. 브리지 픽셀은 CPU로 읽지 않습니다. GPU에서만 만든 렌더 타깃은 다음 프레임에 다시 그려야 합니다.

복구가 끝나면 같은 게스트 리소스 번호로 그리기를 이어갑니다. 하위 컨텍스트를 만드는 명령 도중 연결이 끊겨도 GL 호출을 멈추고 하위 컨텍스트의 번호를 보관합니다. 기존의 잘못된 명령으로 설정된 `ctx->in_error`는 지우지 않습니다. 다른 프로그램과 함께 쓸 때의 제한은 [7장](#7-지원-범위와-실기-검증)에 있습니다.

### 4.5 초안 4의 지연과 자원 사용 제한

| 상황 | 처리 방법 |
| --- | --- |
| 외부 메모리 부족 해소 | 슬롯 해제 시 즉시, 해제가 없어도 250ms 뒤 첫 읽기에서 가져오기를 다시 시도합니다. 영구 거부에는 적용하지 않습니다. |
| 생산자 또는 복사 지연 | 생산자 fence는 대기 없이 확인하고, 새 복사 fence의 대기는 이미지당 4ms로 제한합니다. 늦은 복사가 끝나면 먼저 그 프레임을 사용합니다. GL 드라이버 호출과 프레임 전체의 시간 상한은 아닙니다. |
| 스왑체인 교체 | 다른 이미지가 살아 있는 동안 작업을 끝낸 Vulkan 장치와 인스턴스를 최대 네 쌍 보관합니다. 동시에 살아 있는 이미지끼리는 큐를 공유하지 않습니다. 이미지·메모리·AHB·fence는 재사용하지 않습니다. 마지막 활성 이미지가 사라지거나 컨텍스트가 손실되면 보관한 장치를 비웁니다. |
| 한 번에 여러 창 그리기 | 셰이더 단계별 최대 샘플러 수까지 중복을 제거합니다. 다섯 번째 브리지 텍스처를 읽어도 뒤 명령을 버리지 않습니다. 슬롯 16개와 512MiB 한도는 유지합니다. |
| 영구 거부 | 일반 로그와 별도로 `GB-ANDROID-IMAGE-REFUSED`를 버퍼당 한 번, 프로세스당 최대 16번 남깁니다. 호스트 진단 도구가 이 기록을 읽으면 실패로 처리합니다. 게스트 앱에 전달되는 ACK는 없습니다. |

## 5. 적용과 태블릿 검증

패치 적용과 호스트 빌드는 확인했습니다. 태블릿에서 아래 절차를 실행하지는 않았습니다. `<...>`로 적은 값은 직접 채워야 합니다. 저장소의 기존 게스트 디스플레이 도구(`crates/gb-tools/src/guest_display*`)는 소프트웨어 WSI를 요구하고 크기 변경 진단 변수를 거부하므로, 이 시험에는 쓸 수 없습니다.

### 5.1 패치 적용

저장소 최상위 폴더에서 실행합니다. `SRC`는 D93까지 적용한 virglrenderer 폴더의 **복사본**입니다(안에 `src/`가 있어야 합니다).

```sh
export SRC=<D93 virglrenderer 복사본>
python3 - <<'EOF'
import hashlib, json, os, pathlib, subprocess
src = pathlib.Path(os.environ["SRC"])
patches = pathlib.Path("patches/tb710fu/virglrenderer").resolve()
sha = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
for name in ("draft-resize-linear-preservation",
             "draft-bridge-reclaim-and-recovery",
             "draft-import-refusal-containment",
             "draft-suspend-context-recovery"):
    meta = json.loads((patches / f"{name}.json").read_text())
    patch = patches / f"{name}.patch"
    assert sha(patch) == meta["patch_sha256"], f"{name}: patch hash"
    for item in meta["files"]:
        assert sha(src / item["path"]) == item["sha256"], f"{name}: base {item['path']}"
    for flags in (["--check"], []):
        subprocess.run(["git", "apply", *flags, str(patch)], cwd=src, check=True,
                       env=dict(os.environ, GIT_CEILING_DIRECTORIES=str(src.resolve().parent)))
    for item in meta["files"]:
        assert sha(src / item["path"]) == item["result_sha256"], f"{name}: result {item['path']}"
print("ok")
EOF
```

마지막 줄이 `ok`여야 합니다. `base` 오류가 나면 소스가 D93이 아닙니다.

그다음 기존과 같은 방법으로 `libvirglrenderer.so`를 빌드하고 설치합니다. 이 단계는 검증되지 않았습니다. `guest-wayland-explicit-feedback.json`은 호스트 렌더러의 해시를 `host_renderer_sha256`으로 고정하므로, 렌더러를 바꾸면 그 검증도 다시 해야 합니다.

### 5.2 초안 1을 켤 때만 필요한 어댑터 설정

이 작업 트리의 `configure_image_bridge()`는 기본 `crosvm_debian`의 private Venus 프로필에서만 호스트가 명시한 `GB_ANDROID_IMAGE_LINEAR_PROOF_V1=venus-dedicated-linear-v1`을 전달합니다. 기본값은 꺼짐입니다. 다른 프로필이나 잘못된 값은 전달하지 않습니다. 초안 4 복구에는 이 변수가 필요하지 않습니다. 설치된 어댑터의 동작은 아래 시험에서 프로세스 환경으로 확인합니다.

### 5.3 준비

**호스트(PC)** 에서 로그를 받습니다. 시험마다 VM을 새로 시작하세요. 이 로그는 crosvm 프로세스마다 기본 32줄, 상태 32줄, 렌더러 16줄, 영구 거부 16줄까지 남깁니다. 복구 메시지는 별도입니다. 정상 버퍼 하나에도 기본 로그를 약 3줄씩 씁니다.

```sh
export ANDROID_SERIAL=<기기 일련번호>
adb -s "$ANDROID_SERIAL" logcat -T 1 -v threadtime | grep --line-buffered -E 'GB-ANDROID-IMAGE(-(LAYOUT|STATE|RENDERER|RECOVERY|REFUSED))?:' | tee host.log
```

Vulkan 창을 하나 띄웠는데도 한 줄도 나오지 않으면 렌더러 로그가 logcat으로 오지 않는 것입니다. 렌더러는 기본적으로 crosvm의 표준 오류에 쓰며, 이 출력이 logcat까지 가는지는 확인하지 못했습니다. 이때는 어댑터에서 crosvm에 `VIRGL_LOG_FILE=<쓰기 가능한 경로>/virgl-%PID%.log`를 설정해 파일로 받으세요.

루트 셸을 쓸 수 있으면 변수와 fd 수도 확인합니다.

```sh
# 태블릿의 루트 셸
PID=$(pgrep -o -f '[c]rosvm_debian')
tr '\0' '\n' < /proc/$PID/environ | grep '^GB_'
ls /proc/$PID/fd | wc -l        # 시험 전후 값을 비교
```

**게스트(VM 안, uid 1000)** 에서 공통 환경을 설정합니다.

```sh
export XDG_RUNTIME_DIR=/run/user/1000
export WAYLAND_DISPLAY=wayland-0                      # wayland-0, 1, 2만 허용
export GB_OWNED_COMPOSITOR_PID=$(pgrep -o -u 1000 -x weston)   # 컴포지터가 weston이 아니면 이름 변경
export MESA_SHADER_CACHE_DISABLE=true
unset WAYLAND_SOCKET MESA_VK_WSI_DEBUG GB_VKCUBE_OWNED_RESIZE_V1 GB_VKCUBE_OWNED_FIXED_V1 GB_VKCUBE_OWNED_SOAK_V1
unset GB_VKCUBE_OWNED_RAPID_RESUME_V1 GB_VKCUBE_HOST_WAKE_V1
RAPID=<draft-rapid-resize-resume-diagnostic을_적용한_vkcube>
RESIZE=<owned-resize-diagnostic을 적용한 vkcube>
SOAK=<owned-soak-window를 적용한 vkcube>
```

네이티브 Venus 경로에 필요한 변수(Venus ICD 등)는 기존 네이티브 표시 시험과 똑같이 설정하세요. PID가 틀리면 프로그램이 `owned_compositor_peer`로 거부하므로 엉뚱한 컴포지터에 연결될 위험은 없습니다.

### 5.4 시험 A: 크기 변경 (`owned-resize-diagnostic`)

```sh
GB_VKCUBE_OWNED_RESIZE_V1=owned-maximize-v1 \
  "$RESIZE" --wsi wayland --width 640 --height 480 --c 2300 | tee resize.log
echo "exit=${PIPESTATUS[0]}"      # bash 기준
```

프로그램은 400프레임에 최대화하고 1400프레임에 되돌립니다. 60fps면 약 40초 걸리고, 90초를 넘기면 알람으로 종료됩니다. 호스트에서 각 단계마다 두 장씩 화면을 저장합니다. 게스트에 `GB_OWNED_RESIZE_SAMPLE`이 나올 때마다 한 번 실행하세요.

```sh
adb exec-out screencap -p > sample-1.png      # sample-1부터 sample-6까지
```

| 확인할 것 | 통과 |
| --- | --- |
| 게스트 출력 | `GB_OWNED_RESIZE_CREATE`에 `"old_swapchain_supplied":true`가 있고, `SAMPLE` 6줄과 `GB_OWNED_RESIZE_COMPLETED`가 나옴. `exit=0` |
| 화면 | 최대화 전, 최대화 중, 복원 후의 각 두 장에서 큐브 각도가 서로 다름 |
| 다른 창 | 시험하는 동안 옆에 띄운 터미널에 글자가 계속 입력됨 |
| 호스트 로그 | 새 크기의 `GB-ANDROID-IMAGE-LAYOUT` 줄이 `refused=0`. `resource_read_skipped`가 계속 나오지 않음 |

`COMPLETED` 줄에는 `"presentation_verified":false`가 들어 있습니다. 이 프로그램은 스왑체인이 다시 만들어졌는지만 확인하며, 화면에 보였다는 증명은 아닙니다.

구성에 따라 새 크기의 `LAYOUT` 줄은 이렇게 달라질 것으로 예상합니다. 기본 로그는 32줄까지만 남으므로 복원 단계의 줄은 잘릴 수 있습니다.

| 구성 | `modifier` | `refused` | 예상 화면 |
| --- | --- | --- | --- |
| D93, 게스트 수정 없음 | `72057594037927935` | `4` | 전체가 멈춤 |
| 초안 4개, 초안 1의 변수 꺼짐 | `72057594037927935` | `4` | 큐브 창만 안 보이고 나머지는 정상 |
| 초안 4개, 초안 1의 변수 켜짐 | `0` | `0` | 모두 정상 |
| 게스트 `explicit-feedback` 적용 | `0` | `0` | 모두 정상 |

`refused`는 크기 1, plane 수 2, modifier 4, 형식 8, stride 16, 전체 바이트 32, 범위 64, seek 128 중 해당하는 값의 합입니다.

### 5.5 시험 B: 빠른 크기 변경과 회수

Vulkan-Tools v1.4.304의 `cube/cube.c`가 있는 **실험용 복사본**에서 다음 순서로 적용하고 기존 방식으로 Wayland용 vkcube를 빌드합니다. 기존 세 패치는 문맥이 없는 조각이 있어 `--unidiff-zero`가 필요합니다. 아래 명령은 저장소 최상위에서 시작합니다.

```sh
CUBE_DIR=<원본_cube.c가_있는_실험용_폴더>
P="$PWD/patches/tb710fu/vulkan-tools"
(
  set -e
  python3 tests/virglrenderer_drafts/run_tests.py --cube-source "$CUBE_DIR/cube.c"
  cd "$CUBE_DIR"
  export GIT_CEILING_DIRECTORIES="$(dirname "$(pwd -P)")"
  for name in owned-resize-diagnostic owned-fixed-window owned-soak-window; do
    git apply --unidiff-zero "$P/$name.patch"
  done
  git apply "$P/draft-rapid-resize-resume-diagnostic.patch"
)
```

게스트에서 [5.3](#53-준비)의 환경을 설정하고 실행합니다. `RAPID`는 새로 빌드한 바이너리 경로입니다.

```sh
unset GB_VKCUBE_HOST_WAKE_V1
GB_VKCUBE_OWNED_RAPID_RESUME_V1=owned-rapid-resume-v1 \
  "$RAPID" --wsi wayland --width 640 --height 480 --c 600 > rapid.log
echo "exit=$?"
```

- 16번째 프레임부터 최대화와 복원을 여섯 번 반복합니다. 요청 간격은 최소 8프레임이고 요청마다 32프레임 안에 크기가 맞는 새 configure, 이전 스왑체인을 넘긴 재생성, 새 스왑체인의 present가 필요합니다. `VK_SUCCESS`와 `VK_SUBOPTIMAL_KHR`를 인정합니다. 그 present 직후 스왑체인이 또 바뀌면 다음 present를 기다립니다.
- 세 번째 복원 뒤 기본값으로 3초간 그리기만 쉽니다. 태블릿 화면까지 끄려면 [시험 D](#57-시험-d-화면-끄기와-복귀)를 사용합니다. 600프레임, 240초 알람, 스왑체인당 이미지 4개, configure 64회, 기존 스왑체인을 넘긴 재생성 16회가 상한입니다. 기존 fixed·resize·soak 모드와 동시에 켜면 거부합니다.
- **통과 조건**은 종료 코드 0, `GB_OWNED_RAPID_CONFIRMED` 12건, 복귀 뒤 1번째와 32번째 present의 `SAMPLE` 두 건, `GB_OWNED_RAPID_COMPLETED` 한 건입니다. 마지막 복원 확인 뒤에도 두 번 이상 present해야 합니다. 실제 화면 움직임과 창을 닫은 뒤의 fd 수는 따로 비교합니다.
- `quarantine_pending` 뒤에 `quarantine_reaped`가 나오면 회수된 것입니다. `slot_refused` 뒤에 창이 돌아오지 않거나 종료할 때마다 fd 수가 계속 늘어나면 실패입니다.

### 5.6 시험 C: 슬롯 부족

> D93에서는 VM 화면이 멈출 것으로 예상합니다. 먼저 VM 안의 작업을 저장하세요. 멈추면 VM을 다시 시작해야 합니다.

창 6개를 동시에 띄웁니다. 창마다 이미지를 3~4개 쓰므로 16개 한도를 넘습니다.

```sh
for i in 1 2 3 4 5 6; do
  GB_VKCUBE_OWNED_SOAK_V1=owned-soak-v1 timeout -s TERM $((30 + i * 10)) \
    "$SOAK" --wsi wayland --width 640 --height 480 --c 1000000 > "slots-$i.log" 2>&1 &
  sleep 2
done
wait
```

첫 창은 40초 뒤에 닫히고, 나머지는 약 12초 간격으로 닫힙니다.

- **통과:** 호스트 로그에 `"event":"slot_refused"`가 나오고, 그동안 다른 창과 터미널은 계속 움직임. 보이지 않던 창은 앞의 창이 닫히면 나타남.
- `slot_refused`가 한 번도 없으면 한도에 닿지 않은 것이므로 시험이 성립하지 않습니다. 창 수를 늘리세요.

### 5.7 시험 D: 화면 끄기와 복귀

[호스트 도구](../tests/virglrenderer_drafts/run_device_resume.py)는 세 번째 복원까지 확인한 다음에만 **지정한 태블릿**에 `KEYCODE_SLEEP`을 보냅니다. `dumpsys power`에서 처음에 `Awake`, 대기 전후에 `Asleep` 또는 `Dozing`, 깨운 뒤에 `Awake`를 확인하고 게스트 표준 입력에 `resume` 한 줄을 보냅니다. 중간에 상태 확인이 실패해도 깨우기를 시도합니다. 무선 adb가 끊기면 전원 버튼으로 직접 깨워야 할 수 있습니다. 화면 잠금은 해제하지 않습니다.

게스트에는 5.3의 환경과 Venus ICD를 설정하는 실행 스크립트를 준비합니다. 그 스크립트의 마지막 부분은 아래와 같습니다. 게스트의 다른 owned 모드는 꺼 둡니다.

```sh
export GB_VKCUBE_OWNED_RAPID_RESUME_V1=owned-rapid-resume-v1
export GB_VKCUBE_HOST_WAKE_V1=owned-stdin-v1
exec "$RAPID" --wsi wayland --width 640 --height 480 --c 600
```

호스트에서 5.3의 로그 수집을 시작한 뒤 실행합니다. `ssh -T`는 입출력을 그대로 전달하는 게스트 접속 방법의 예입니다. `GUEST`와 `GUEST_SCRIPT`는 실제 접속 대상과 게스트 안의 스크립트 경로로 지정합니다.

```sh
python3 tests/virglrenderer_drafts/run_device_resume.py \
  --serial "$ANDROID_SERIAL" --seconds 5 --renderer-log host.log \
  -- ssh -T "$GUEST" "$GUEST_SCRIPT"
```

- 5초, 30초, 120초를 각각 새 VM에서 시험합니다. 게스트는 2초 미만 또는 180초 초과의 중단, 잘못된 응답, 중복 복귀를 거부합니다. `--renderer-log`를 생략하면 호스트 로그 검사는 하지 않습니다. 지정하면 이번 실행 도중 추가된 로그에서 브리지 기록 부재, 영구 거부, 복구 불가 상태, 복구 완료가 없는 손실을 실패로 처리합니다.
- 컨텍스트가 손실됐다면 `GB-ANDROID-IMAGE-RECOVERY: context_lost` 뒤에 `context_recreated`가 있어야 합니다. 정상적인 복귀에서는 손실이 일어나지 않을 수도 있습니다. 지연된 복사를 알리는 `refresh_deferred`만으로 실패로 판단하지 않습니다.
- **화면 확인**은 별도입니다. 복귀 뒤 잠금을 풀고 `adb exec-out screencap -p`로 한 초 간격의 두 화면을 비교합니다. 큐브가 움직이고 다른 터미널에도 글자가 입력되어야 합니다. `guest_suspend_delta_ms`는 게스트가 본 BOOTTIME과 MONOTONIC 경과 시간의 차이입니다. 전원 상태, 이 값, present 성공만으로 깊은 절전 진입이나 실제 표시를 증명할 수 없습니다.

### 5.8 시험 E: 10분 연속 실행 (`owned-soak-window`)

```sh
GB_VKCUBE_OWNED_SOAK_V1=owned-soak-v1 timeout -s INT 605 \
  "$SOAK" --wsi wayland --width 640 --height 480 --c 1000000 > soak.log 2>&1
echo "exit=$?"
```

| `exit` | 뜻 |
| --- | --- |
| `124` | 605초까지 살아 있어 `timeout`이 멈춤. **통과** |
| `2` | 프로그램이 스스로 거부했거나 일찍 끝남. `soak.log`의 `GB_OWNED_SOAK` 줄에서 `stage` 확인 |
| 그 밖 | 비정상 종료 |

이 명령은 전경에서 실행하세요. 스크립트에서 `&`로 띄우면 `SIGINT`가 무시될 수 있습니다. 시작, 5분, 10분에 화면을 두 장씩 저장해 큐브가 움직이는지도 확인합니다.

### 5.9 되돌리기

설치 전에 백업한 D93 `libvirglrenderer.so`를 다시 설치하고 VM을 새로 시작합니다. 초안 1만 끄려면 호스트 환경에서 `GB_ANDROID_IMAGE_LINEAR_PROOF_V1`을 지우면 됩니다. 초안 2~4에는 따로 끄는 변수가 없습니다.

## 6. 확인한 것과 확인하지 않은 것

### 초안 1~3을 검증할 때 기록한 D93 비교

실제 명령 디코더를 llvmpipe(소프트웨어 렌더러)로 실행하고 브리지의 GPU 부분만 모의로 바꿨습니다. 매 프레임 "문제가 생긴 창"과 "다른 창"을 함께 그렸습니다.

| 상황 | D93 | 초안 1~3 |
| --- | --- | --- |
| 정상 버퍼 | 정상 | 정상 |
| `INVALID` 버퍼, 증명 없음 | 다른 창도 멈춤. 슬롯 1개, fd 1개 누수 | 그 창만 안 보임. 누수 없음 |
| `INVALID` 버퍼, 증명 일치 | 다른 창도 멈춤 | 정상 표시 |
| 17번째 버퍼 | 다른 창도 멈춤 | 그 창만 안 보이다가 자리가 나면 표시 |
| 복사 지연 후 복귀 | 복귀 뒤에도 멈춤 | 지연된 동안만 안 보이고 복귀 뒤 정상 |
| 브리지 장치 손실 | 다른 창도 멈춤 | 앱이 새 버퍼를 보내면 정상 |

### 오프라인으로 다시 실행하기

저장소 최상위에서 Python 3.9 이상, Git, GNU C11을 지원하는 컴파일러와 POSIX 스레드만 있으면 기본 시험을 실행할 수 있습니다. macOS와 Linux에서 실행했습니다. 소스 다운로드, 외부 경로, Vulkan SDK, GPU, adb가 필요하지 않습니다.

```sh
python3 tests/virglrenderer_drafts/run_tests.py
python3 tests/virglrenderer_drafts/run_tests.py --sanitize
```

[실행기](../tests/virglrenderer_drafts/run_tests.py)는 저장소의 원본 헤더에 D93까지의 패치와 초안을 적용해 컴파일합니다. 디코더와 EGL 함수는 [D93 발췌본](../tests/virglrenderer_drafts/d93.inc)과 실제 패치에서 가져옵니다. 기본 시험은 GL 저장 공간과 GPU 호출을 모의로 대체하고 실제 fd를 사용합니다. 모의 시험만으로 픽셀 표시를 검증할 수는 없습니다.

전체 소스도 검증하려면 `VIRGL_REPO`에 로컬 Droid-VM/virglrenderer Git 저장소를 지정합니다. 실행기는 현재 체크아웃을 바꾸지 않고 `android-image-bridge.json`에 고정된 커밋 `718f00f8b0483112f804925cf51576a8cade8046`을 임시 폴더에서 읽습니다. 플랫폼 패치 6개, 브리지와 D93까지의 변경을 차례로 적용합니다. 필요한 Git 객체가 로컬에 없으면 다운로드하지 않고 멈춥니다. `CUBE_ORIGINAL`은 패치하지 않은 Vulkan-Tools v1.4.304의 `cube/cube.c` 경로입니다.

```sh
python3 tests/virglrenderer_drafts/run_tests.py --sanitize \
  --virgl-repo "$VIRGL_REPO" --cube-source "$CUBE_ORIGINAL"
```

D93이 이미 준비되어 있으면 `--virgl-repo "$VIRGL_REPO"` 대신 `--d93 "$SRC"`를 사용할 수 있습니다. `SRC`에는 초안 적용 전의 `src/`가 있어야 합니다. 각 패치의 적용 전후, 역적용, 재적용 때 SHA-256을 비교하고 기본 시험의 발췌 함수와 전체 소스도 대조합니다. `--cube-source`는 별도로 생략하거나 단독으로 사용할 수 있습니다.

실제 디코더와 GLES 픽셀을 확인하려면 Linux에서 `--llvmpipe`도 지정합니다. 준비한 D93을 사용할 때는 `Android.bp`, `src/`, `tests/`, `prebuilt-intermediates/`가 모두 필요합니다. Debian 12 arm64에서 GCC, libdrm, libepoxy, Mesa EGL과 llvmpipe로 시험했습니다. 개발 헤더와 라이브러리는 미리 설치해 둡니다.

```sh
python3 tests/virglrenderer_drafts/run_tests.py --sanitize \
  --d93 "$SRC" --cube-source "$CUBE_ORIGINAL" --llvmpipe
```

소프트웨어 렌더러에서는 드라이버의 프로세스 수명 할당 때문에 누수 검사만 끕니다. ASan과 UBSan 오류는 즉시 실패로 처리하며 슬롯, 바이트, EGLImage, fd는 별도로 확인합니다.

### 이번에 확인한 결과

| 시험 | 결과 |
| --- | --- |
| D93 재구성 | 지정한 네 경로의 일반 파일 345개가 기존 시험에 쓴 D93 복사본과 바이트 단위로 일치 |
| virglrenderer 초안 1~4 및 Vulkan-Tools 기존 3개와 새 초안 | 두 스택 모두 `git apply --check`, 적용, 역적용, 재적용 및 해시 일치 |
| 수명과 자원 회수 | 초안 1~3에서 기존 13/13, 초안 1~4에서 21/21. 보류 중 닫기, 재가져오기, 장치 재사용과 손실 포함 |
| 모의 디코더와 브리지 | 23/23. 기존 6개, EGL 및 GL 손실, 바인딩·할당 재시도, 복귀 반복, 복구 불가 상태, 비활성 경로, 텍스처 5개와 잘못된 명령 포함 |
| 실제 vrend 디코더와 llvmpipe | 14/14. 기존 6개와 하위 컨텍스트 연결 도중의 손실을 포함한 복구 8개. 초록색 창과 프레임마다 움직이는 다른 창의 빨간 모서리를 픽셀로 확인. 반복 시험은 같은 게스트 객체로 8번 복구 |
| 초안 1의 Venus 배치 증명 | 실제 이미지·메모리 함수에 모의 드라이버를 연결해 LINEAR 판단과 dma-buf·OPAQUE 내보내기 통과 |
| 빠른 크기 변경과 복귀 진단 | 실제 C 도우미 8/8, 모의 호스트 제어 시험 3/3. Linux arm64 Wayland용 vkcube 빌드 성공. 599프레임 요청은 종료 코드 2로 거부 |
| Android NDK 27.1 arm64 API 35 | 변경한 C 파일 6개 모두 `-Werror`로 컴파일. 기본 헤더로 70/72. Debian libdrm의 `xf86drm.h`와 AOSP `android-15.0.0_r1`의 liblog·libcutils 헤더를 추가해 72/72 성공. 수정하지 않은 DRM 코드에서 경고 6개 |

같은 vkcube 실행 파일로 **Weston 10.0.1의 헤드리스 Wayland와 Mesa Lavapipe**에서 두 번 실행했습니다. 첫 실행은 게스트가 3초 쉬었고, 두 번째는 호스트 제어기가 태블릿 조작 대신 모의 대기 후 표준 입력으로 응답했습니다. 두 번 모두 640×480과 1024×736 사이에서 12회 교체를 확인했습니다. 64번째 프레임 직후 멈췄다가 복귀한 뒤 536번, 전체 600번 present에 성공했습니다. 네트워크를 끈 컨테이너에서 실행했고 실제 절전이나 패널 표시는 시험하지 않았습니다.

### 기존 회귀 시험

저장소에 포함되지 않은 고정 입력을 임시 복사본에 준비하고 기존 시험 파일을 수정 없이 실행했습니다. 초안 추가 전후의 결과는 같았습니다.

- `android_image_*.py` 30개, `native_import_transactional_staging.py` 3개, `vulkan_cube_fixed_window_patch.py`와 `vulkan_cube_resize_patch.py` 5개가 통과했습니다.
- `vulkan_cube_soak_window_patch.py`는 `owned-soak-window.json`의 `terminal_soak.rs` 해시 불일치로 초기화에서 중단됐습니다. 기존 cube 패치와 소스 해시를 따로 확인한 뒤 변경하지 않은 시험 본문 세 개는 모두 통과했습니다.
- `native_import_ack_protocol.py`는 `docs/tb710fu-native-import-ack-feasibility-20261020.json`이 없어 초기화에서 중단됐습니다. 별도로 D93, Mesa 25.0.7, Android common `3a7d1771d492`의 소스로 두 시험 본문과 Rust 모형 8개를 실행해 통과했습니다. 누락된 보고서의 입력 해시는 확인할 수 없습니다.

두 초기화 실패는 그대로 남아 있습니다. 기존 매니페스트나 통과 조건은 변경하지 않았습니다.

## 7. 지원 범위와 실기 검증

- **복구 범위**는 내부 EGL을 쓰는 브리지 컴포지터입니다. 다른 소유자의 EGLImage, 외부 또는 매핑된 메모리, 별도 텍스처 뷰, 쿼리·스트림 출력, 공유가 필요한 GLsync 등 안전하게 옮길 수 없는 상태가 있으면 `unsupported_live_state`를 기록하고 복구를 보류합니다. 이 경우 VM을 다시 시작해야 할 수 있습니다. GPU에만 있던 내용을 모두 보존하지는 않습니다.
- **게스트 ACK**는 호스트 로그와 별개입니다. 현재 게스트의 비동기 제출·완료 경로에는 버퍼별 가져오기 결과가 없습니다. 게스트 커널과 Mesa까지 변경하는 프로토콜은 이 패치에 포함하지 않았습니다.
- **실기에서 남은 확인**은 Android용 `libvirglrenderer.so` 링크와 설치, 실제 gralloc·Adreno·EGL_ANDROID, crosvm과 게스트 실행, 절전 깊이 및 화면 움직임입니다. 게스트가 LINEAR 하나와 전용 할당을 보내는지, 장치 재사용이 실제로 얼마나 빨라지는지도 측정해야 합니다.
