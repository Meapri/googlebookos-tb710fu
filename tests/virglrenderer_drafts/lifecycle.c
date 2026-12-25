/* SPDX-License-Identifier: Apache-2.0
 * Bridge lifecycle and regression scenarios. Each runs in a new process.
 */
#define _GNU_SOURCE
#include "mock_gpu.h"

#define CHECK(x)                                                                                      \
    do {                                                                                              \
        if (!(x)) {                                                                                   \
            printf("FAIL %s:%d %s\n", mode, __LINE__, #x);                                            \
            exit(1);                                                                                  \
        }                                                                                             \
    } while (0)
#ifdef GB_IMAGE_WAIT_NS
#define FIRST_POLL_MS(t) ((t) == 0)
#else
#define FIRST_POLL_MS(t) ((t) > 1900)
#endif
static const char *mode;
static int source;
static struct gb_android_image *mk(void)
{
    begins = barriers = 0;
    return gb_android_image_create(32, 32, 0x34324241, 0, 1, source, 256, 0);
}
static bool refresh(struct gb_android_image *g) { return gb_android_image_refresh(g); }
static unsigned slots(void) { return atomic_load(&gb_image_slots); }
static unsigned polls;
static int last_timeout;
static int poll_eintr(struct pollfd *p, nfds_t n, int t)
{
    (void)n;
    last_timeout = t;
    if (polls++ < 3) {
        errno = EINTR;
        return -1;
    }
    p->revents = POLLIN;
    return 1;
}
static int poll_never(struct pollfd *p, nfds_t n, int t)
{
    (void)n;
    last_timeout = t;
    polls++;
    p->revents = 0;
    return 0;
}
static VkResult submit_result;
static VKAPI_ATTR VkResult VKAPI_CALL submit_fails(VkQueue q, uint32_t n, const VkSubmitInfo *i,
                                                   VkFence f)
{
    (void)q;
    (void)n;
    (void)i;
    (void)f;
    return submit_result;
}
static void *reaper(void *x)
{
    (void)x;
    for (int i = 0; i < 200; i++)
        gb_android_image_reap();
    return NULL;
}
int main(int argc, char **argv)
{
    if (argc != 2)
        return 2;
    mode = argv[1];
    setenv("GB_ANDROID_IMAGE_BRIDGE_V1", "diagnostic-linear-v1", 1);
    source = source_fd();
    unsigned fds = fd_count();
    successful_imports = true;
    if (!strcmp(mode, "rapid_resize_late_fence")) {
        /* 40 swapchain generations; the newest buffer of each is torn down while
         * its copy still runs and completes before the next generation. */
        for (unsigned gen = 0; gen < 40; gen++) {
            struct gb_android_image *c[4];
            for (unsigned i = 0; i < 4; i++) {
                c[i] = mk();
                if (!c[i]) {
                    printf("FAIL %s: import refused in generation %u\n", mode, gen);
                    return 1;
                }
                wait_result = i == 3 ? VK_TIMEOUT : VK_SUCCESS;
                status = VK_NOT_READY;
                bool ok = refresh(c[i]);
                CHECK(ok == (i != 3));
                status = VK_NOT_READY;
            }
            for (unsigned i = 0; i < 4; i++)
                gb_android_image_destroy(c[i]);
            CHECK(slots() >= 1);
            status = VK_SUCCESS;
        }
        gb_android_image_destroy(NULL);
        CHECK(slots() == 0 && gb_image_backing_bytes == 0 && fd_count() == fds);
    } else if (!strcmp(mode, "late_fence_recovers")) {
        struct gb_android_image *g = mk();
        CHECK(g);
        wait_result = VK_SUCCESS;
        status = VK_NOT_READY;
        CHECK(refresh(g));
        wait_result = VK_TIMEOUT;
        CHECK(!refresh(g) && g->pending);
        status = VK_NOT_READY;
        unsigned w = waits, s = submits;
        CHECK(!refresh(g) && waits == w && submits == s); /* no wait, no second copy */
        status = VK_SUCCESS;
        wait_result = VK_SUCCESS;
#ifdef GB_IMAGE_WAIT_NS
        /* The late frame must be reachable even when every wait times out. */
        CHECK(refresh(g) && !g->pending && !g->failed && submits == s);
#endif
        CHECK(refresh(g) && !g->pending && !g->failed && submits == s + 1);
        gb_android_image_destroy(g);
        CHECK(slots() == 0 && fd_count() == fds);
    } else if (!strcmp(mode, "device_lost_is_reclaimed")) {
        struct gb_android_image *g = mk();
        CHECK(g);
        wait_result = VK_TIMEOUT;
        status = VK_NOT_READY;
        CHECK(!refresh(g));
        status = VK_ERROR_DEVICE_LOST;
        gb_android_image_destroy(g);
        CHECK(slots() == 0 && fd_count() == fds && destroyed_device == 1);
    } else if (!strcmp(mode, "unproven_stays_quarantined")) {
        struct gb_android_image *g = mk();
        CHECK(g);
        wait_result = VK_TIMEOUT;
        status = VK_NOT_READY;
        CHECK(!refresh(g));
        gb_android_image_destroy(g);
        status = VK_ERROR_OUT_OF_HOST_MEMORY;
        gb_android_image_destroy(NULL);
        CHECK(slots() == 1 && destroyed_device == 0);
        status = VK_SUCCESS;
        gb_android_image_destroy(NULL);
        CHECK(slots() == 0 && fd_count() == fds);
    } else if (!strcmp(mode, "poll_eintr")) {
        struct gb_android_image *g = mk();
        CHECK(g);
        wait_result = VK_SUCCESS;
        status = VK_NOT_READY;
        poll_hook = poll_eintr;
        CHECK(refresh(g) && polls == 4 && FIRST_POLL_MS(last_timeout));
        gb_android_image_destroy(g);
        CHECK(slots() == 0);
    } else if (!strcmp(mode, "slow_producer")) {
        struct gb_android_image *g = mk();
        CHECK(g);
        wait_result = VK_SUCCESS;
        status = VK_NOT_READY;
        poll_hook = poll_never;
        CHECK(!refresh(g) && !g->failed && FIRST_POLL_MS(last_timeout)); /* no frame yet: skip */
        CHECK(!refresh(g) && last_timeout == 0);                         /* and do not stall again */
        poll_hook = NULL;
        CHECK(refresh(g));
        unsigned s = submits;
        poll_hook = poll_never;
        CHECK(refresh(g) && submits == s && FIRST_POLL_MS(last_timeout)); /* last complete frame */
        poll_hook = NULL;
        CHECK(refresh(g) && submits == s + 1);
        gb_android_image_destroy(g);
        CHECK(slots() == 0 && fd_count() == fds);
    } else if (!strcmp(mode, "sync_export_failure")) {
        struct gb_android_image *g = mk();
        CHECK(g);
        wait_result = VK_SUCCESS;
        status = VK_NOT_READY;
        CHECK(refresh(g));
        dma_valid = false;
        CHECK(refresh(g) && !g->failed);
        dma_valid = true;
        CHECK(refresh(g));
        gb_android_image_destroy(g);
        CHECK(slots() == 0);
    } else if (!strcmp(mode, "submit_out_of_memory")) {
        struct gb_android_image *g = mk();
        CHECK(g);
        status = VK_NOT_READY;
        wait_result = VK_SUCCESS;
        PFN_vkQueueSubmit real = g->QueueSubmit;
        g->QueueSubmit = submit_fails;
        submit_result = VK_ERROR_OUT_OF_DEVICE_MEMORY;
        CHECK(!refresh(g) && !g->pending && !g->failed);
        begins = barriers = 0;
        g->QueueSubmit = real;
        CHECK(refresh(g));
        g->QueueSubmit = submit_fails;
        submit_result = VK_ERROR_OUT_OF_HOST_MEMORY;
        CHECK(refresh(g)); /* old frame intact */
        gb_android_image_destroy(g);
        CHECK(slots() == 0 && fd_count() == fds);
    } else if (!strcmp(mode, "submit_device_lost")) {
        struct gb_android_image *g = mk();
        CHECK(g);
        status = VK_NOT_READY;
        g->QueueSubmit = submit_fails;
        submit_result = VK_ERROR_DEVICE_LOST;
        CHECK(!refresh(g) && g->failed && g->pending);
        status = VK_ERROR_DEVICE_LOST;
        CHECK(!refresh(g) && !g->pending);
        gb_android_image_destroy(g);
        CHECK(slots() == 0 && fd_count() == fds);
    } else if (!strcmp(mode, "concurrent_reapers")) {
        for (unsigned i = 0; i < 16; i++) {
            struct gb_android_image *g = mk();
            CHECK(g);
            wait_result = VK_TIMEOUT;
            status = VK_NOT_READY;
            CHECK(!refresh(g));
            gb_android_image_destroy(g);
        }
        CHECK(slots() == 16 && !mk());
        pthread_t t[8];
        for (int i = 0; i < 8; i++)
            CHECK(!pthread_create(&t[i], NULL, reaper, NULL));
        for (int i = 0; i < 8; i++)
            CHECK(!pthread_join(t[i], NULL));
        CHECK(slots() == 16 && destroyed_device == 0);
        status = VK_SUCCESS;
        gb_android_image_reap();
        CHECK(slots() == 0 && destroyed_device == 16 && fd_count() == fds);
    } else if (!strcmp(mode, "deferred_import")) {
        struct gb_android_image *old[16];
        for (int i = 0; i < 16; i++) {
            old[i] = mk();
            CHECK(old[i]);
        }
        struct gb_android_bridge *a = gb_android_bridge_open(32, 32, 0x34324241, 0, 1, source, 256, 0),
                                 *b = gb_android_bridge_open(32, 32, 0x34324241, 0, 1, source, 256, 0);
        CHECK(a && b && a->fd >= 0);
        CHECK(!gb_android_bridge_admit(a) && !gb_android_bridge_admit(b));
        int d = ioctl_count;
        for (int i = 0; i < 1000; i++)
            CHECK(!gb_android_bridge_admit(a) && !gb_android_bridge_admit(b));
        CHECK(ioctl_count == d); /* refusal costs nothing per draw */
        gb_android_image_destroy(old[0]);
        CHECK(gb_android_bridge_admit(a) && a->fd == -1 && !gb_android_bridge_admit(b) && b->fd >= 0);
        gb_android_image_destroy(old[1]);
        CHECK(gb_android_bridge_admit(b));
        begins = barriers = 0;
        status = VK_NOT_READY;
        wait_result = VK_SUCCESS;
        CHECK(refresh(a->image));
        gb_android_bridge_close(a);
        gb_android_bridge_close(b);
        for (int i = 2; i < 16; i++)
            gb_android_image_destroy(old[i]);
        CHECK(slots() == 0 && gb_image_backing_bytes == 0 && fd_count() == fds);
    } else if (!strcmp(mode, "allocation_failure_retries")) {
        struct gb_android_image *old = mk();
        CHECK(old);
        struct gb_android_bridge *a = gb_android_bridge_open(32, 32, 0x34324241, 0, 1, source, 256, 0);
        ahb_fails = true;
        CHECK(!gb_android_bridge_admit(a) && a->fd >= 0);
        int d = ioctl_count;
        for (int i = 0; i < 100; i++)
            CHECK(!gb_android_bridge_admit(a));
        CHECK(ioctl_count == d && slots() == 1); /* its own cleanup must not re-arm it */
        ahb_fails = false;
        gb_android_image_destroy(old);
        CHECK(gb_android_bridge_admit(a) && a->fd == -1);
        gb_android_bridge_close(a);
        CHECK(slots() == 0 && fd_count() == fds);
    } else if (!strcmp(mode, "permanent_refusal")) {
        struct gb_android_bridge *a =
            gb_android_bridge_open(32, 32, 0x34325258, 0x00ffffffffffffffull, 1, source, 256, 0);
        CHECK(!gb_android_bridge_admit(a) && a->fd == -1);
        struct gb_android_image *g = mk();
        CHECK(g);
        gb_android_image_destroy(g);
        int d = ioctl_count;
        CHECK(!gb_android_bridge_admit(a) && ioctl_count == d);
        gb_android_bridge_close(a);
        CHECK(slots() == 0 && fd_count() == fds);
#ifdef GB_IMAGE_WAIT_NS
    } else if (!strcmp(mode, "idle_device_reuse")) {
        struct gb_android_image *anchor = mk();
        CHECK(anchor && refresh(anchor));
        VkDevice device = VK_NULL_HANDLE;
        VkInstance instance = VK_NULL_HANDLE;
        VkFence last = VK_NULL_HANDLE;
        for (unsigned i = 0; i < 40; i++) {
            status = VK_NOT_READY;
            struct gb_android_image *g = mk();
            CHECK(g && g->device != anchor->device && g->instance != anchor->instance);
            CHECK(refresh(g));
            if (i)
                CHECK(g->device == device && g->instance == instance && g->fence != last);
            device = g->device;
            instance = g->instance;
            last = g->fence;
            gb_android_image_destroy(g);
            CHECK(gb_idle_count == 1 && slots() == 1 && released == i + 1 && destroyed_fence == i + 1);
            CHECK(!destroyed_device && fd_count() == fds + 1);
        }
        gb_android_image_destroy(anchor);
        CHECK(!gb_idle_count && destroyed_device == 2 && released == 41 && unloads == 2);
    } else if (!strcmp(mode, "idle_device_reset")) {
        struct gb_android_bridge *b = gb_android_bridge_open(32, 32, 0x34324241, 0, 1, source, 256, 0);
        CHECK(b && gb_android_bridge_admit(b) && refresh(b->image));
        struct gb_android_image *g[6];
        for (unsigned i = 0; i < 6; i++) {
            status = VK_NOT_READY;
            g[i] = mk();
            CHECK(g[i] && refresh(g[i]));
        }
        for (unsigned i = 0; i < 6; i++)
            gb_android_image_destroy(g[i]);
        CHECK(gb_idle_count == 4 && destroyed_device == 2 && slots() == 1);
        gb_android_bridge_invalidate(b);
        CHECK(!gb_idle_count && destroyed_device == 7 && !slots());
        gb_android_bridge_close(b);
    } else if (!strcmp(mode, "idle_lost_excluded")) {
        struct gb_android_image *anchor = mk(), *g = mk();
        CHECK(anchor && g && refresh(g));
        g->QueueSubmit = submit_fails;
        submit_result = VK_ERROR_DEVICE_LOST;
        CHECK(!refresh(g) && g->failed);
        status = VK_ERROR_DEVICE_LOST;
        gb_android_image_destroy(g);
        CHECK(!gb_idle_count && destroyed_device == 1 && slots() == 1);
        gb_android_image_destroy(anchor);
    } else if (!strcmp(mode, "wake_reimport")) {
        struct gb_android_bridge *b = gb_android_bridge_open(32, 32, 0x34324241, 0, 1, source, 256, 0);
        CHECK(b && gb_android_bridge_admit(b) && refresh(b->image));
        int owned = b->image->sync_fd;
        gb_android_bridge_invalidate(b);
        gb_android_bridge_invalidate(b);
        CHECK(!b->image && !b->retiring && !b->tried && b->fd == owned);
        CHECK(!slots() && !gb_image_backing_bytes && released == 1 && destroyed_fence == 1);
        CHECK(fcntl(owned, F_GETFD) >= 0 && fd_count() == fds + 1);
        status = VK_NOT_READY;
        begins = barriers = 0;
        CHECK(gb_android_bridge_admit(b) && refresh(b->image));
        CHECK(b->fd == -1 && b->image->copied && slots() == 1);
        gb_android_bridge_close(b);
        CHECK(destroyed_fence == 2 && released == 2);
    } else if (!strcmp(mode, "wake_pending") || !strcmp(mode, "wake_close_pending")) {
        struct gb_android_bridge *b = gb_android_bridge_open(32, 32, 0x34324241, 0, 1, source, 256, 0);
        wait_result = VK_TIMEOUT;
        CHECK(b && gb_android_bridge_admit(b) && !refresh(b->image));
        gb_android_bridge_invalidate(b);
        CHECK(!b->image && b->retiring && b->retiring->pending && slots() == 1);
        int count = ioctl_count;
        for (int i = 0; i < 100; i++)
            CHECK(!gb_android_bridge_admit(b) && !released && count == ioctl_count);
        CHECK(submits == 1 && waits == 1 && !destroyed_device);
        if (!strcmp(mode, "wake_close_pending")) {
            gb_android_bridge_close(b);
            CHECK(gb_image_quarantine && slots() == 1 && !released);
            status = VK_ERROR_DEVICE_LOST;
            gb_android_image_reap();
            CHECK(destroyed_device == 1 && released == 1);
        } else {
            status = VK_SUCCESS;
            CHECK(gb_android_bridge_admit(b) && !b->retiring && released == 1);
            CHECK(slots() == 1 && destroyed_fence == 1 && b->fd == -1);
            gb_android_bridge_close(b);
        }
    } else if (!strcmp(mode, "wake_refusal")) {
        struct gb_android_bridge *b =
            gb_android_bridge_open(32, 32, 0x34324241, 0x00ffffffffffffffull, 1, source, 256, 0);
        atomic_store(&gb_image_diag.reports, 32);
        CHECK(b && !gb_android_bridge_admit(b) && b->fd == -1);
        CHECK(strstr(last_log, "permanent_refusal") && strstr(last_log, "GB-ANDROID-IMAGE-REFUSED:"));
        gb_android_bridge_refuse(b);
        CHECK(atomic_load(&gb_refusal_reports) == 1);
        gb_android_bridge_invalidate(b);
        CHECK(!gb_android_bridge_admit(b) && !slots() && !dl_count);
        gb_android_bridge_close(b);
    } else if (!strcmp(mode, "allocation_backoff")) {
        struct gb_android_bridge *b = gb_android_bridge_open(32, 32, 0x34324241, 0, 1, source, 256, 0);
        ahb_fails = true;
        CHECK(b && !gb_android_bridge_admit(b) && b->fd >= 0);
        ahb_fails = false;
        int d = ioctl_count;
        CHECK(b->retry_ms > gb_retry_time_ms());
        for (unsigned i = 0; i < 1000; i++)
            CHECK(!gb_android_bridge_admit(b) && d == ioctl_count);
        b->retry_ms = gb_retry_time_ms(); /* deterministic expiration without a sleep */
        CHECK(gb_android_bridge_admit(b) && b->image && b->fd == -1);
        gb_android_bridge_close(b);
#endif
    } else {
        printf("unknown %s\n", mode);
        return 2;
    }
    CHECK(slots() == 0 && gb_image_backing_bytes == 0 && fd_count() == fds);
    CHECK(!gb_image_quarantine && atomic_load(&gb_image_diag.pending) == 0);
    CHECK(atomic_load(&gb_image_diag.active) == 0 && atomic_load(&gb_image_diag.quarantined) == 0);
#ifdef GB_IDLE_DEVICES
    CHECK(gb_idle_count == 0);
#endif
    CHECK(dl_count == dl_closed && destroyed_device == destroyed_instance);
    CHECK(fcntl(source, F_GETFD) >= 0 && close(source) == 0);
    printf("PASS %s\n", mode);
    return 0;
}
