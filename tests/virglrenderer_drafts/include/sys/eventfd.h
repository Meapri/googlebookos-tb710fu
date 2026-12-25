/* SPDX-License-Identifier: Apache-2.0
 * Only the mock's eventfd(1) is used. Return a real, readable descriptor.
 */
#pragma once
#include <assert.h>
#include <fcntl.h>
#include <unistd.h>
#define EFD_CLOEXEC O_CLOEXEC
static int eventfd(unsigned value, int flags)
{
    assert(value == 1 && flags == EFD_CLOEXEC);
    int p[2];
    if (pipe(p)) return -1;
    assert(fcntl(p[0], F_SETFD, FD_CLOEXEC) == 0);
    assert(write(p[1], "x", 1) == 1);
    close(p[1]);
    return p[0];
}
