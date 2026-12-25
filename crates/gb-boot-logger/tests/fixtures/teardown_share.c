/* SPDX-License-Identifier: GPL-2.0-only */
/* Reuse the original fault suite, then inject races at the exact point at
 * which the real share driver drops its locks and waits on the pool. */
#include "gunyah_runtime_share_mock.h"
#include "gb-runtime-share.h"
static unsigned long ticks;
#define jiffies ticks
#define msecs_to_jiffies(ms) (ms)
#define time_before(a, b) ((long)((a) - (b)) < 0)
static int gb_gunyah_pool_wait(u64 bytes, long timeout);
static bool underfilled;
static int control(struct gh_vm *vm, u64 bytes, bool query, u32 *avail, u32 *served, u32 *held)
{
	if (pool_result == -ENOSPC) {
		*avail = 1020;
		*held = underfilled ? 1020 : 1024;
	}
	return gb_gunyah_pool_control(vm, bytes, query, avail, served, held);
}
#define gb_gunyah_pool_control control
#include "gb-runtime-share.c"
#undef gb_gunyah_pool_control
#include "share_cases.h"

static enum { DRAIN, LOSE_RACE, TIMEOUT, INTERRUPT, STARTED, MM_CHANGED } scenario;
static int waits;
static int gb_gunyah_pool_wait(u64 bytes, long timeout)
{
	assert(bytes == GHSM_POOL_WINDOW_2048);
	if (!timeout)
		return pool_result;
	/* A real release and a concurrent status transition must be possible. */
	assert(!pthread_mutex_trylock(&gb_share_lock));
	mutex_unlock(&gb_share_lock);
	assert(!pthread_rwlock_trywrlock(&vm.status_lock));
	assert(atomic_load(&vm_file.refs) == 2);
	assert(timeout == GB_BIND_WAIT_MS - waits * 600L);
	waits++;
	ticks += 600;
	if (scenario == STARTED)
		vm.vm_status = GH_RM_VM_STATUS_RUNNING;
	if (scenario == MM_CHANGED)
		task.mm = &mm2;
	assert(!pthread_rwlock_unlock(&vm.status_lock));
	if (scenario == TIMEOUT)
		return -EBUSY;
	if (scenario == INTERRUPT)
		return -EINTR;
	if (scenario != LOSE_RACE)
		pool_result = 0;
	return 0;
}

static void bind_case(u64 window, bool query, int error, int expected, int expected_waits)
{
	struct ghsm_bind_ram_pool pool = { .vm_fd = 11, .memory_size = window, .flags = query };
	int before = pool_controls;

	ticks = ~0UL - 200; /* deadline crosses the jiffies wrap */
	vm.vm_status = GH_RM_VM_STATUS_NO_STATE;
	task.mm = &mm1;
	waits = 0;
	pool_result = error;
	assert(gb_share_ioctl(NULL, GHSM_BIND_RAM_POOL, (unsigned long)&pool) == expected);
	assert(waits == expected_waits && atomic_load(&vm_file.refs) == 1);
	/* The fourth lost-race wake arrives after the original deadline. */
	int retries = scenario == LOSE_RACE ? waits - 1 : (scenario == DRAIN ? waits : 0);
	assert(pool_controls == before + 1 + retries);
	if (expected)
		assert(!pool.available_2m && !pool.served_2m && !pool.held_2m);
	else
		assert(pool.available_2m == 1024 && pool.held_2m == 1024);
}

int main(void)
{
	const u64 large = GHSM_POOL_WINDOW_2048;
	_Static_assert(GHSM_CHECK_RAM_POOL == 0x471a, "non-mutating status ABI");
	original_share_cases();
	int before = pool_controls;
	assert(gb_share_ioctl(NULL, GHSM_CHECK_RAM_POOL, 1) == -EINVAL);
	pool_result = -EBUSY;
	assert(gb_share_ioctl(NULL, GHSM_CHECK_RAM_POOL, 0) == -EBUSY);
	pool_result = 0;
	assert(!gb_share_ioctl(NULL, GHSM_CHECK_RAM_POOL, 0));
	assert(pool_controls == before && !waits);
	scenario = DRAIN;
	bind_case(large, false, -EBUSY, 0, 1);
	bind_case(large, false, -ENOSPC, 0, 1);
	underfilled = true;
	bind_case(large, false, -ENOSPC, -ENOSPC, 0);
	underfilled = false;
	bind_case(GHSM_POOL_WINDOW_512, false, -EBUSY, -EBUSY, 0);
	bind_case(large, true, -EBUSY, -EBUSY, 0);
	bind_case(large, false, -EALREADY, -EALREADY, 0);
	copy_out_fail = true;
	bind_case(large, false, 0, -EFAULT, 0);
	copy_out_fail = false;
	scenario = TIMEOUT;
	bind_case(large, false, -EBUSY, -EBUSY, 1);
	bind_case(large, false, -ENOSPC, -ENOSPC, 1);
	scenario = INTERRUPT;
	bind_case(large, false, -EBUSY, -EINTR, 1);
	scenario = STARTED;
	bind_case(large, false, -EBUSY, -EBUSY, 1);
	scenario = MM_CHANGED;
	bind_case(large, false, -EBUSY, -EPERM, 1);
	scenario = LOSE_RACE;
	bind_case(large, false, -EBUSY, -EBUSY, 4);
	puts("Bind wait, interruption, deadline and lock model passed.");
}
