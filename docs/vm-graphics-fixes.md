# VM 그래픽 수정안: 창 크기 변경, 버퍼 회수, 화면 복귀

TB710FU의 리눅스 VM에서 Vulkan 창의 크기를 바꾸거나 화면을 껐다 켤 때 생기는 문제의 원인과, 이를 고치는 virglrenderer 패치 초안 3개를 설명합니다.

> **지금 상태: 태블릿에서 실행한 것은 없습니다.** 세 패치는 PC에서 모의(mock) GPU와 소프트웨어 렌더러로만 시험했습니다. Android용 `libvirglrenderer.so`도 아직 링크하지 않았습니다. 무엇을 확인했고 무엇이 남았는지는 [6장](#6-확인한-것과-확인하지-않은-것)에 있습니다.

## 1. 요약

가장 큰 문제는 **창 하나의 버퍼가 거부되면 VM 화면 전체가 멈춘다**는 것입니다. 크기 변경, 버퍼 부족, 화면 복귀는 모두 이 상황을 일으키는 계기입니다.

| # | 원인 | 사용자가 보는 증상 | 고치는 초안 |
| --- | --- | --- | --- |
| [3.1](#31-크기를-바꾸면-linear-표시가-사라진다) | 크기 변경 뒤 게스트가 LINEAR 버퍼를 `INVALID`로 표시함 | 크기를 바꾼 창이 거부됨 | 초안 1 (게스트 쪽 기존 패치가 우선) |
| [3.2](#32-버퍼-하나가-거부되면-화면-전체가-멈춘다) | 거부 하나가 컴포지터 컨텍스트를 영구 오류로 만듦 | 모든 창이 멈춤 | 초안 2(읽기), 초안 3(가져오기) |
| [3.3](#33-스왑체인이-겹치면-슬롯과-바이트-한도에-걸린다) | 이전 스왑체인과 새 스왑체인이 겹쳐 16칸 또는 512MiB를 넘음 | 빠른 크기 변경 중 멈춤 | 초안 3 |
| [3.4](#34-격리된-버퍼를-회수하지-않는다) | 복사가 끝나기 전에 닫힌 버퍼를 영원히 붙잡아 둠 | 크기 변경을 반복하면 결국 거부됨 | 초안 2 |
| [3.5](#35-잠깐의-실패를-영구-실패로-기록한다) | 2초 지연이나 `EINTR` 한 번으로 버퍼를 영구 실패 처리함 | 화면을 켠 뒤 멈춘 채로 남음 | 초안 2 |

`AHardwareBuffer`를 다시 가져올 때 크기나 형식이 어긋나는 문제는 **찾지 못했습니다**. 근거는 [3.6](#36-ahardwarebuffer-재가져오기-불일치는-찾지-못했다)에 있습니다.

권장 순서:

1. 초안 세 개를 순서대로 모두 적용하되, 초안 1의 환경 변수는 끈 채로 둡니다. 초안 3은 초안 1과 2 위에서 만들었습니다.
2. `INVALID` 문제는 게스트의 `guest-wayland-explicit-feedback` 패치로 먼저 고칩니다.
3. 그 패치를 쓸 수 없는 프로그램이 남으면 초안 1의 변수를 켭니다.

### 파일

| 초안 | 패치 | 켜는 방법 |
| --- | --- | --- |
| 1. LINEAR 배치를 호스트가 증명 | [`draft-resize-linear-preservation.patch`](../patches/tb710fu/virglrenderer/draft-resize-linear-preservation.patch) | `GB_ANDROID_IMAGE_LINEAR_PROOF_V1=venus-dedicated-linear-v1` (기본 꺼짐) |
| 2. 회수와 복구 | [`draft-bridge-reclaim-and-recovery.patch`](../patches/tb710fu/virglrenderer/draft-bridge-reclaim-and-recovery.patch) | 새 변수 없음. 기존 브리지를 켜면 적용됨 |
| 3. 거부의 영향을 창 하나로 제한 | [`draft-import-refusal-containment.patch`](../patches/tb710fu/virglrenderer/draft-import-refusal-containment.patch) | 새 변수 없음. 기존 브리지를 켜면 적용됨 |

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

브리지는 `GB_ANDROID_IMAGE_BRIDGE_V1=diagnostic-linear-v1`일 때만 동작합니다. 이 값은 `crates/gb-boot-logger/examples/crosvm_runtime_adapter.rs:17`의 `configure_image_bridge()`가 설정합니다.

### 패치 스택

이 저장소는 설치한 렌더러의 버전을 D91, D92, D93으로 부릅니다. 아래 줄 번호는 따로 적지 않으면 **D93까지 적용한 소스** 기준입니다.

```text
android-image-bridge → layout-diagnostics → opaque-formats
   → swapchain-budget (D91) ──→ quarantine-reaper      설치 안 됨. D93에는 적용되지 않음
   → state-diagnostics (D92)
   → backing-budget (D93)   ← 지금 설치된 버전
        ├─→ native-import-transactional-staging        설치 안 됨. 초안 3과 목적이 겹치는 다른 방법
        └─→ 초안 1 → 초안 2 → 초안 3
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

**제한:** 호스트가 메모리를 할당하는 `GB_VENUS_GUEST_VRAM_V1=host`에서만 동작합니다. 현재 프로필은 이 값을 씁니다(`crosvm_runtime_adapter.rs:456`). 게스트 VRAM을 쓰면 메모리가 가져오기로 들어와 증명이 생기지 않습니다.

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

## 5. 적용과 태블릿 검증

아래 절차는 아직 실행해 보지 않았습니다. `<...>`로 적은 값은 직접 채워야 합니다. 저장소의 기존 게스트 디스플레이 도구(`crates/gb-tools/src/guest_display*`)는 소프트웨어 WSI를 요구하고 크기 변경 진단 변수를 거부하므로, 이 시험에는 쓸 수 없습니다.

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
             "draft-import-refusal-containment"):
    meta = json.loads((patches / f"{name}.json").read_text())
    patch = patches / f"{name}.patch"
    assert sha(patch) == meta["patch_sha256"], f"{name}: patch hash"
    for item in meta["files"]:
        assert sha(src / item["path"]) == item["sha256"], f"{name}: base {item['path']}"
    subprocess.run(["patch", "--batch", "--fuzz=0", "-p1", "-i", str(patch)], cwd=src, check=True)
    for item in meta["files"]:
        assert sha(src / item["path"]) == item["result_sha256"], f"{name}: result {item['path']}"
print("ok")
EOF
```

마지막 줄이 `ok`여야 합니다. `base` 오류가 나면 소스가 D93이 아닙니다.

그다음 기존과 같은 방법으로 `libvirglrenderer.so`를 빌드하고 설치합니다. 이 단계는 검증되지 않았습니다. `guest-wayland-explicit-feedback.json`은 호스트 렌더러의 해시를 `host_renderer_sha256`으로 고정하므로, 렌더러를 바꾸면 그 검증도 다시 해야 합니다.

### 5.2 초안 1을 켤 때만 필요한 어댑터 변경

지금은 저장소의 어떤 코드도 초안 1의 변수를 설정하지 않습니다. 켜려면 `crosvm_runtime_adapter.rs`를 다음과 같이 바꿔야 합니다. 이 문서의 작업 범위 밖이라 **적용하지 않았습니다.**

```diff
 fn configure_image_bridge(command: &mut Command, private_venus: bool, name: Option<&str>) {
     // An inherited diagnostic flag must never change an unrelated VM profile.
     command.env_remove("GB_ANDROID_IMAGE_BRIDGE_V1");
+    command.env_remove("GB_ANDROID_IMAGE_LINEAR_PROOF_V1");
     if private_venus && name == Some(DEFAULT) {
         command.env("GB_ANDROID_IMAGE_BRIDGE_V1", "diagnostic-linear-v1");
+        command.env("GB_ANDROID_IMAGE_LINEAR_PROOF_V1", "venus-dedicated-linear-v1");
     }
 }
```

기존 시험 `image_bridge_selection_clears_unrelated_inherited_policies`에도 새 변수를 추가하세요.

### 5.3 준비

**호스트(PC)** 에서 로그를 받습니다. 시험마다 VM을 새로 시작하세요. 이 로그는 crosvm 프로세스마다 기본 32줄, 상태 32줄, 렌더러 16줄까지만 남고, 정상 버퍼 하나에도 기본 로그를 약 3줄씩 씁니다.

```sh
export ANDROID_SERIAL=<기기 일련번호>
adb logcat -c
adb logcat -v threadtime | grep --line-buffered -E 'GB-ANDROID-IMAGE(-(LAYOUT|STATE|RENDERER))?:' | tee host.log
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
| 초안 3개, 초안 1의 변수 꺼짐 | `72057594037927935` | `4` | 큐브 창만 안 보이고 나머지는 정상 |
| 초안 3개, 초안 1의 변수 켜짐 | `0` | `0` | 모두 정상 |
| 게스트 `explicit-feedback` 적용 | `0` | `0` | 모두 정상 |

`refused`는 다음 값의 합입니다: 크기 1, plane 수 2, modifier 4, 형식 8, stride 16, 전체 바이트 32, 범위 64, seek 128.

### 5.5 시험 B: 반복 크기 변경과 회수

이 진단 프로그램은 최대화와 복원을 한 번만 합니다. 빠른 크기 변경을 자동으로 시험하는 도구는 아직 없으므로, 시험 A를 다섯 번 반복하면서 다른 Vulkan 창의 테두리를 손으로 빠르게 끌어 크기를 바꿉니다.

```sh
for i in 1 2 3 4 5; do
  GB_VKCUBE_OWNED_RESIZE_V1=owned-maximize-v1 \
    "$RESIZE" --wsi wayland --width 640 --height 480 --c 2300 > "resize-$i.log"
  echo "run=$i exit=$?"
done
```

- **통과:** 다섯 번 모두 `exit=0`이고 큐브가 계속 보임. 창을 모두 닫으면 crosvm의 fd 수가 시작할 때 수준으로 돌아옴.
- 로그에 `quarantine_pending`이 나와도 뒤에 같은 크기의 `quarantine_reaped`가 나오면 정상입니다. 초안 2가 회수한 것입니다.
- **실패:** `slot_refused` 뒤에 화면이 돌아오지 않거나, 시험할 때마다 fd 수가 계속 늘어남.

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

복귀 전용 진단은 없습니다. 장시간 창을 띄운 채 화면을 껐다 켭니다. USB를 연결하면 기기가 깊은 절전에 들어가지 않을 수 있으므로, 무선 adb로 연결하고 USB를 뽑은 상태에서도 한 번 더 시험하세요.

```sh
# 게스트
GB_VKCUBE_OWNED_SOAK_V1=owned-soak-v1 "$SOAK" --wsi wayland --width 640 --height 480 --c 1000000
```

```sh
# 호스트
for seconds in 5 30 120; do
  adb shell input keyevent KEYCODE_SLEEP;  sleep "$seconds"
  adb shell input keyevent KEYCODE_WAKEUP; sleep 10
  adb exec-out screencap -p > "wake-$seconds-a.png"; sleep 1
  adb exec-out screencap -p > "wake-$seconds-b.png"
done
```

잠금 화면이 있으면 캡처하기 전에 직접 풉니다.

- **통과:** 세 번 모두 `a`와 `b`에서 큐브 각도가 다르고, 터미널에 글자가 입력됨.
- 로그의 `refresh_deferred`는 실패가 아닙니다. 복사가 늦어서 다음에 다시 확인한다는 뜻입니다.
- `device_lost`가 나오고 큐브만 멈췄다면 브리지의 Vulkan 장치를 잃은 것입니다. 창 크기를 바꿔 새 버퍼를 만들게 했을 때 돌아와야 합니다.
- **실패:** 화면 전체가 멈추거나 까맣게 남음. 로그에 브리지 오류가 없다면 [7장](#7-남은-문제)의 GL 컨텍스트 손실을 의심하세요.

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

설치 전에 백업한 D93 `libvirglrenderer.so`를 다시 설치하고 VM을 새로 시작합니다. 초안 1만 끄려면 어댑터에서 `GB_ANDROID_IMAGE_LINEAR_PROOF_V1`을 지우면 됩니다. 초안 2와 3에는 따로 끄는 변수가 없습니다.

## 6. 확인한 것과 확인하지 않은 것

### 수정 전후 비교

실제 명령 디코더를 llvmpipe(소프트웨어 렌더러)로 실행하고 브리지의 GPU 부분만 모의로 바꿨습니다. 매 프레임 "문제가 생긴 창"과 "다른 창"을 함께 그렸습니다.

| 상황 | D93 | 초안 1~3 |
| --- | --- | --- |
| 정상 버퍼 | 정상 | 정상 |
| `INVALID` 버퍼, 증명 없음 | 다른 창도 멈춤. 슬롯 1개, fd 1개 누수 | 그 창만 안 보임. 누수 없음 |
| `INVALID` 버퍼, 증명 일치 | 다른 창도 멈춤 | 정상 표시 |
| 17번째 버퍼 | 다른 창도 멈춤 | 그 창만 안 보이다가 자리가 나면 표시 |
| 복사 지연 후 복귀 | 복귀 뒤에도 멈춤 | 지연된 동안만 안 보이고 복귀 뒤 정상 |
| 브리지 장치 손실 | 다른 창도 멈춤 | 앱이 새 버퍼를 보내면 정상 |

### 실행한 검사

| 검사 | 결과 |
| --- | --- |
| 세 초안을 D93에 적용, 되돌리기, 재적용 (`--fuzz=0`, 기록된 해시와 비교) | 통과 |
| 브리지 수명 시험, 모의 GPU, ASan/UBSan | 초안 1~3에서 13/13 통과. 같은 시험 중 D93에서 실행할 수 있는 9개는 D93에서 모두 실패. 빠른 크기 변경은 14번째 스왑체인에서 거부됨 |
| 위 표의 전체 경로 시험 6개 | 초안 1~3에서 6/6 통과. D93은 1/6 |
| 초안 1의 배치 증명 시험 | 통과 |
| arm64 Android 오브젝트 컴파일 (NDK 27.1, API 35) | 72개 중 70개 성공, 새 경고 없음. 실패한 `drm_renderer.c`와 `os_misc.c`는 시스템 헤더가 없어서이며 D93에서도 똑같이 실패함 |
| 기존 virglrenderer 패치 시험 7개 파일 | 저장소 복사본에서 33/33 통과 |

`tests/`, `crates/`, `scripts/`에는 패치 폴더의 파일 목록을 훑는 코드가 없습니다. 그래서 새 파일을 추가해도 기존 패치 시험에 영향을 주지 않습니다.

### 확인하지 않은 것

- 태블릿에서의 모든 동작: 실제 gralloc, Adreno 드라이버, `EGL_ANDROID` 이미지, crosvm, 게스트
- Android용 `libvirglrenderer.so` 링크와 설치
- `scripts/check.sh`, `cargo test`, vulkan-tools 패치의 파이썬 시험
- 실제 게스트가 3.1의 경로에서 LINEAR 하나와 전용 할당을 보내는지. Mesa 25.0.7 소스로만 확인함

수명 시험과 전체 경로 시험의 소스는 저장소에 넣지 않았습니다. 초안을 채택한다면 `tests/`에 추가해야 합니다.

## 7. 남은 문제

초안으로 고치지 않은 것입니다.

1. **GL 컨텍스트 손실:** vrend에는 GL/EGL 컨텍스트를 잃었을 때 복구하는 코드가 없습니다. 절전 중 드라이버가 컨텍스트를 버리면 초안을 적용해도 VM을 다시 시작해야 합니다.
2. **조용한 거부:** 영구 거부된 창은 보이지 않지만 앱은 알 수 없습니다.
3. **재시도 조건:** 자리가 없어 미뤄진 버퍼는 다른 브리지 이미지가 해제될 때만 다시 시도합니다. 브리지 밖의 이유로 메모리가 부족했다면 메모리가 생겨도 바로 다시 시도하지 않습니다.
4. **GL 스레드 대기:** 앱의 그리기나 GPU 복사가 늦으면 GL 스레드가 최대 2초씩 멈춥니다. 초안 2는 같은 지연에서 반복해서 기다리지 않게 줄였을 뿐입니다.
5. **이미지마다 VkInstance와 VkDevice 생성:** 크기 변경 때마다 비용이 듭니다. 얼마나 걸리는지는 재지 않았습니다.
6. **그리기 한 번에 브리지 텍스처 5개 이상:** 여전히 `EIO`를 반환하고 그 명령 버퍼의 나머지를 버립니다(`vrend_renderer.c:875`).
7. **진단 도구 부족:** 빠른 크기 변경과 화면 복귀를 자동으로 시험하는 `vulkan-tools` 진단이 없습니다.
