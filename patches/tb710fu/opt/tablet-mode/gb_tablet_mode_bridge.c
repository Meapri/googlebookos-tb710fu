/*
 * gb_tablet_mode_bridge.c
 *
 * Zero-polling-overhead bridge translating Lenovo Yoga Tab (TB710FU) Pogo
 * Keyboard (17ef:6271, lenovo_keyboard.ko) attach/detach state into native
 * Linux EV_SW / SW_TABLET_MODE events via /dev/uinput.
 *
 * Googlebook OS (Android 17) pipeline:
 *   /dev/uinput (SW_TABLET_MODE: 1=detached/tablet, 0=attached/laptop)
 *     -> EventHub / SwitchInputMapper -> InputManagerService.notifySwitch()
 *     -> DesktopDeviceStateProvider (DEVICE_STATE_TABLET=3 vs DEVICE_STATE_OPEN=2)
 *     -> DesktopDisplayModeController (WINDOWING_MODE_FULLSCREEN=1 vs FREEFORM=5)
 *     -> NexusLauncherRelease (Taskbar/Hotseat mode) & DesktopPowerService (wakeup)
 *
 * Runs unprivileged as uid=uhid, gid=uhid with zero Linux capabilities.
 */

#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/input.h>
#include <linux/netlink.h>
#include <linux/uinput.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#ifdef __ANDROID__
#include <android/log.h>
#define LOG_TAG "gb_tablet_mode_bridge"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#else
#define LOGI(...) do { fprintf(stderr, "[I] " __VA_ARGS__); fputc('\n', stderr); } while (0)
#define LOGW(...) do { fprintf(stderr, "[W] " __VA_ARGS__); fputc('\n', stderr); } while (0)
#define LOGE(...) do { fprintf(stderr, "[E] " __VA_ARGS__); fputc('\n', stderr); } while (0)
#endif

#define TARGET_VENDOR_ID   0x17efUL
#define TARGET_PRODUCT_ID  0x6271UL

#define UINPUT_PATH        "/dev/uinput"
#define KB_CONNECT_SYSFS   "/sys/devices/platform/soc/soc:lenovo_kb/kb_connect_status"

/* Virtual switch identity: distinct from 17ef:6271 so we never match ourselves. */
#define BRIDGE_BUS_TYPE    BUS_VIRTUAL
#define BRIDGE_VENDOR_ID   0x18d1U
#define BRIDGE_PRODUCT_ID  0x710fU
#define BRIDGE_VERSION     0x0001U
#define BRIDGE_DEV_NAME    "Googlebook TB710FU Tablet Mode Bridge"

/*
 * lenovo_kb_hall_work unregisters Touchpad then Keyboard, then clears
 * lenovo_kb_core->status bit 0 (kb_connect_status -> "0\n"). Waiting 50 ms
 * after a 17ef:6271 remove uevent lets both unregistrations and the sysfs bit
 * clear settle before reading the authoritative final connection state.
 */
#define DETACH_SETTLE_MS       50
#define UINPUT_RETRY_COUNT     50
#define UINPUT_RETRY_DELAY_MS  100
#define UEVENT_BUF_SIZE        4096
#define UEVENT_RCVBUF_BYTES    (256 * 1024)

static volatile sig_atomic_t g_stop = 0;
static volatile sig_atomic_t g_resync = 0;

static void handle_signal(int sig) {
    if (sig == SIGHUP) {
        g_resync = 1;
    } else {
        g_stop = 1;
    }
}

static int64_t now_monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static void sleep_ms(int ms) {
    struct timespec req;
    req.tv_sec = ms / 1000;
    req.tv_nsec = (long)(ms % 1000) * 1000000L;
    while (nanosleep(&req, &req) != 0 && errno == EINTR && !g_stop) {
        /* continue remaining sleep */
    }
}

static int write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t remaining = len;
    while (remaining > 0) {
        ssize_t n = write(fd, p, remaining);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return -1;
        }
        p += (size_t)n;
        remaining -= (size_t)n;
    }
    return 0;
}

/*
 * Reads /sys/devices/platform/soc/soc:lenovo_kb/kb_connect_status.
 * lenovo_keyboard.ko kb_connect_status_show() formats "%d\n" (status & 1).
 * Returns:
 *   1 if connected ("1\n")
 *   0 if disconnected ("0\n")
 *  -1 if unreadable or unexpected format
 */
static int read_kb_connect_status(const char *path) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return -1;
    }

    char buf[16];
    ssize_t n;
    do {
        n = read(fd, buf, sizeof(buf) - 1);
    } while (n < 0 && errno == EINTR);
    close(fd);

    if (n <= 0) {
        return -1;
    }
    buf[n] = '\0';

    const char *p = buf;
    while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
        p++;
    }
    if (*p == '1') {
        return 1;
    }
    if (*p == '0') {
        return 0;
    }
    return -1;
}

static int open_uevent_socket(void) {
    int fd = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC, NETLINK_KOBJECT_UEVENT);
    if (fd < 0) {
        LOGE("socket(NETLINK_KOBJECT_UEVENT) failed: %s", strerror(errno));
        return -1;
    }

    int rcvbuf = UEVENT_RCVBUF_BYTES;
    if (setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf)) != 0) {
        LOGW("setsockopt(SO_RCVBUF=%d) failed: %s", rcvbuf, strerror(errno));
    }

    struct sockaddr_nl addr;
    memset(&addr, 0, sizeof(addr));
    addr.nl_family = AF_NETLINK;
    addr.nl_pid = (uint32_t)getpid();
    addr.nl_groups = 1; /* kernel uevent broadcast group */

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        LOGE("bind(NETLINK_KOBJECT_UEVENT) failed: %s", strerror(errno));
        close(fd);
        return -1;
    }
    return fd;
}

static int create_uinput_tablet_switch(void) {
    int fd = -1;
    for (int attempt = 0; attempt < UINPUT_RETRY_COUNT && !g_stop; attempt++) {
        fd = open(UINPUT_PATH, O_WRONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd >= 0) {
            break;
        }
        if (errno != ENOENT && errno != EACCES) {
            LOGE("open(%s) failed: %s", UINPUT_PATH, strerror(errno));
            return -1;
        }
        sleep_ms(UINPUT_RETRY_DELAY_MS);
    }
    if (fd < 0) {
        LOGE("open(%s) timed out: %s", UINPUT_PATH, strerror(errno));
        return -1;
    }

    if (ioctl(fd, UI_SET_EVBIT, EV_SW) < 0 ||
        ioctl(fd, UI_SET_SWBIT, SW_TABLET_MODE) < 0) {
        LOGE("ioctl(UI_SET_EVBIT/SWBIT) failed: %s", strerror(errno));
        close(fd);
        return -1;
    }

    struct uinput_setup usetup;
    memset(&usetup, 0, sizeof(usetup));
    usetup.id.bustype = BRIDGE_BUS_TYPE;
    usetup.id.vendor = BRIDGE_VENDOR_ID;
    usetup.id.product = BRIDGE_PRODUCT_ID;
    usetup.id.version = BRIDGE_VERSION;
    snprintf(usetup.name, sizeof(usetup.name), "%s", BRIDGE_DEV_NAME);

    if (ioctl(fd, UI_DEV_SETUP, &usetup) < 0) {
        LOGE("ioctl(UI_DEV_SETUP) failed: %s", strerror(errno));
        close(fd);
        return -1;
    }

    if (ioctl(fd, UI_DEV_CREATE) < 0) {
        LOGE("ioctl(UI_DEV_CREATE) failed: %s", strerror(errno));
        close(fd);
        return -1;
    }

    return fd;
}

static int emit_tablet_mode(int uinput_fd, int tablet_mode, int *last_state, bool force) {
    int val = tablet_mode ? 1 : 0;
    if (!force && *last_state == val) {
        return 0;
    }

    struct input_event ev[2];
    memset(ev, 0, sizeof(ev));
    ev[0].type = EV_SW;
    ev[0].code = SW_TABLET_MODE;
    ev[0].value = val;
    ev[1].type = EV_SYN;
    ev[1].code = SYN_REPORT;
    ev[1].value = 0;

    if (write_all(uinput_fd, ev, sizeof(ev)) != 0) {
        LOGE("write(uinput SW_TABLET_MODE=%d) failed: %s", val, strerror(errno));
        return -1;
    }

    *last_state = val;
    LOGI("SW_TABLET_MODE=%d (%s)", val, val ? "tablet/touch mode" : "desktop/keyboard mode");
    return 0;
}

/*
 * Parses PRODUCT=<bus>/<vendor>/<product>/<version> (kernel input_dev_uevent
 * hex format, e.g. "19/17ef/6271/10") and checks for 17ef:6271.
 */
static bool product_matches_target(const char *val) {
    char *end1 = NULL;
    char *end2 = NULL;
    char *end3 = NULL;

    errno = 0;
    (void)strtoul(val, &end1, 16);
    if (errno != 0 || end1 == val || *end1 != '/') {
        return false;
    }

    const char *vstr = end1 + 1;
    unsigned long vendor = strtoul(vstr, &end2, 16);
    if (errno != 0 || end2 == vstr || *end2 != '/') {
        return false;
    }

    const char *pstr = end2 + 1;
    unsigned long product = strtoul(pstr, &end3, 16);
    if (errno != 0 || end3 == pstr || (*end3 != '/' && *end3 != '\0')) {
        return false;
    }

    return vendor == TARGET_VENDOR_ID && product == TARGET_PRODUCT_ID;
}

/*
 * Inspects a single NUL-delimited NETLINK_KOBJECT_UEVENT message.
 * Sets *action_out to +1 on "add", -1 on "remove" if SUBSYSTEM=input and
 * PRODUCT matches 17ef:6271.
 */
static bool parse_target_input_uevent(const char *buf, size_t len, int *action_out) {
    int action = 0;
    bool is_input = false;
    bool is_target = false;

    size_t pos = 0;
    while (pos < len) {
        const char *entry = buf + pos;
        size_t slen = strnlen(entry, len - pos);
        if (slen == 0) {
            pos++;
            continue;
        }

        if (strncmp(entry, "ACTION=", 7) == 0) {
            const char *a = entry + 7;
            if (strcmp(a, "add") == 0) {
                action = 1;
            } else if (strcmp(a, "remove") == 0) {
                action = -1;
            }
        } else if (strcmp(entry, "SUBSYSTEM=input") == 0) {
            is_input = true;
        } else if (strncmp(entry, "PRODUCT=", 8) == 0) {
            if (product_matches_target(entry + 8)) {
                is_target = true;
            }
        }

        pos += slen + 1;
    }

    if (is_input && is_target && action != 0) {
        *action_out = action;
        return true;
    }
    return false;
}

static int sync_from_sysfs(int uinput_fd, const char *sysfs_path, int *last_state, bool force) {
    int connected = read_kb_connect_status(sysfs_path);
    if (connected < 0) {
        LOGW("kb_connect_status unavailable (%s), defaulting to tablet mode (1)", strerror(errno));
        connected = 0;
    }
    int tablet_mode = (connected == 1) ? 0 : 1;
    return emit_tablet_mode(uinput_fd, tablet_mode, last_state, force);
}

int main(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handle_signal;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGTERM, &sa, NULL);
    sigaction(SIGINT, &sa, NULL);
    sigaction(SIGHUP, &sa, NULL);

    /* Bind netlink BEFORE initial sysfs read so no hotplug edge can be lost. */
    int nl_fd = open_uevent_socket();
    if (nl_fd < 0) {
        return 1;
    }

    int uinput_fd = create_uinput_tablet_switch();
    if (uinput_fd < 0) {
        close(nl_fd);
        return 1;
    }

    LOGI("initialized uinput '%s', monitoring 17ef:6271", BRIDGE_DEV_NAME);

    int last_tablet_mode = -1;
    (void)sync_from_sysfs(uinput_fd, KB_CONNECT_SYSFS, &last_tablet_mode, true);

    bool pending_settle = false;
    int64_t settle_deadline_ms = 0;
    char uevent_buf[UEVENT_BUF_SIZE];

    while (!g_stop) {
        if (g_resync) {
            g_resync = 0;
            pending_settle = false;
            (void)sync_from_sysfs(uinput_fd, KB_CONNECT_SYSFS, &last_tablet_mode, false);
        }

        int timeout_ms = -1;
        if (pending_settle) {
            int64_t remaining = settle_deadline_ms - now_monotonic_ms();
            if (remaining <= 0) {
                pending_settle = false;
                (void)sync_from_sysfs(uinput_fd, KB_CONNECT_SYSFS, &last_tablet_mode, false);
                continue;
            }
            timeout_ms = (remaining > INT_MAX) ? INT_MAX : (int)remaining;
        }

        struct pollfd pfd;
        pfd.fd = nl_fd;
        pfd.events = POLLIN;
        pfd.revents = 0;

        int pr = poll(&pfd, 1, timeout_ms);
        if (pr < 0) {
            if (errno == EINTR) {
                continue;
            }
            LOGE("poll() failed: %s", strerror(errno));
            break;
        }

        if (pr == 0) {
            /* One-shot detach settle timer expired. */
            pending_settle = false;
            (void)sync_from_sysfs(uinput_fd, KB_CONNECT_SYSFS, &last_tablet_mode, false);
            continue;
        }

        if (pfd.revents & POLLIN) {
            ssize_t n = recv(nl_fd, uevent_buf, sizeof(uevent_buf) - 1, MSG_DONTWAIT);
            if (n < 0) {
                if (errno == EINTR || errno == EAGAIN) {
                    continue;
                }
                if (errno == ENOBUFS) {
                    LOGW("uevent socket overrun (ENOBUFS), resyncing from sysfs");
                    pending_settle = false;
                    (void)sync_from_sysfs(uinput_fd, KB_CONNECT_SYSFS, &last_tablet_mode, false);
                    continue;
                }
                LOGE("recv(uevent) failed: %s", strerror(errno));
                break;
            }
            if (n == 0) {
                continue;
            }
            uevent_buf[n] = '\0';

            int action = 0;
            if (parse_target_input_uevent(uevent_buf, (size_t)n, &action)) {
                if (action > 0) {
                    /* Keyboard/Touchpad 17ef:6271 attached -> Desktop/Keyboard Mode (0). */
                    pending_settle = false;
                    (void)emit_tablet_mode(uinput_fd, 0, &last_tablet_mode, false);
                } else {
                    /*
                     * 17ef:6271 device removed -> arm 50 ms one-shot settle timer
                     * so both Touchpad and Keyboard finish unregistering and
                     * kb_connect_status reflects the final state.
                     */
                    pending_settle = true;
                    settle_deadline_ms = now_monotonic_ms() + DETACH_SETTLE_MS;
                }
            }
        }
    }

    LOGI("shutting down");
    if (ioctl(uinput_fd, UI_DEV_DESTROY) < 0) {
        LOGW("ioctl(UI_DEV_DESTROY) failed: %s", strerror(errno));
    }
    close(uinput_fd);
    close(nl_fd);
    return 0;
}
