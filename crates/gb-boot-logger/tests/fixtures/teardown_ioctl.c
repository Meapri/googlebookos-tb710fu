/* Linux linker fixture for the real adapter. No test switches in firmware. */
#define _GNU_SOURCE
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>

int __real_open64(const char *, int, ...);
int __real_ioctl(int, unsigned long, ...);
static int share_fd = -1;

int __wrap_open64(const char *name, int flags, ...)
{
	if (!strcmp(name, "/dev/gunyah_share")) {
		assert((flags & O_ACCMODE) == O_RDONLY);
		assert(flags & O_CLOEXEC);
		assert(*getenv("FIXTURE_CHECKS")); /* even open is forbidden on other profiles */
		share_fd = __real_open64("/dev/null", flags);
		return share_fd;
	}
	if (!strcmp(name, "/proc/meminfo"))
		return __real_open64("meminfo", flags);
	if (flags & O_CREAT) {
		va_list args;
		va_start(args, flags);
		mode_t mode = va_arg(args, mode_t);
		va_end(args);
		return __real_open64(name, flags, mode);
	}
	return __real_open64(name, flags);
}

struct pool_info {
	uint32_t flags, capacity, available, held;
	uint64_t window, reserved;
};

int __wrap_ioctl(int fd, unsigned long request, ...)
{
	static size_t next;
	const char *script = getenv("FIXTURE_CHECKS");
	va_list args;

	va_start(args, request);
	if (request == FIONBIO) { /* non-blocking Android metadata socket */
		int *enabled = va_arg(args, int *);
		va_end(args);
		return __real_ioctl(fd, request, enabled);
	}
	assert(fd == share_fd && fd >= 0);
	assert(next < strlen(script) || *script == '*');
	char step = *script == '*' ? '*' : script[next++];
	fprintf(stderr, "fixture_query=%c\n", step);
	if (request == _IO(0x47, 0x1a)) {
		assert(va_arg(args, unsigned long) == 0);
		va_end(args);
		switch (step) {
		case 'I': return 0;
		case '*': case 'B': errno = EBUSY; return -1;
		case 'N': errno = ENOSPC; return -1;
		case 'U': errno = ENOTTY; return -1;
		case 'E': errno = EIO; return -1;
		default: abort();
		}
	}
	assert(request == _IOWR(0x47, 0x19, struct pool_info));
	struct pool_info *out = va_arg(args, struct pool_info *);
	va_end(args);
	assert(!memcmp(out, &(struct pool_info){0}, sizeof(*out)));
	*out = (struct pool_info){0, 1024, 1021, 1024, 2042ULL << 20, 0};
	switch (step) {
	case 'r': errno = ENOTTY; return -1;
	case 'd': out->available = 1020; break;
	case 'n': out->available = out->held = 1020; break;
	case 'a': break;
	case 'm': out->reserved = 1; break;
	case 'l': *out = (struct pool_info){0, 2048, 2045, 2048, 4090ULL << 20, 0}; break;
	default: abort();
	}
	return 0;
}
