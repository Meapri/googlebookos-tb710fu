/* SPDX-License-Identifier: Apache-2.0
 * The same GPU dispatch table backs the portable and Mesa tests. The staged
 * include is the repository's existing mock with fault injection hooks.
 */
#pragma once
#include <assert.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <errno.h>
#include <dirent.h>
#include <time.h>

static bool ahb_fails;
static int (*poll_hook)(struct pollfd *, nfds_t, int);
static int test_poll(struct pollfd *p, nfds_t n, int timeout)
{
    return poll_hook ? poll_hook(p, n, timeout) : poll(p, n, timeout);
}
#define poll test_poll
#include "gpu_mock.inc"
#undef poll
#undef vrend_printf

/* Track all real descriptors, including high numbers under heavy test loads. */
static unsigned fd_count(void)
{
#ifdef __APPLE__
    DIR *d = opendir("/dev/fd");
#else
    DIR *d = opendir("/proc/self/fd");
#endif
    assert(d);
    unsigned count = 0;
    while (readdir(d)) count++;
    closedir(d);
    return count;
}

static int source_fd(void)
{
    char name[] = "dma-source-XXXXXX";
    int fd = mkstemp(name);
    assert(fd >= 0);
    assert(unlink(name) == 0);
    assert(fcntl(fd, F_SETFD, FD_CLOEXEC) == 0);
    assert(ftruncate(fd, 8192) == 0);
    return fd;
}
