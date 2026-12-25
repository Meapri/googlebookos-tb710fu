/* SPDX-License-Identifier: GPL-2.0-only */
/* The R2 reserve core and patched driver run unchanged. Explicit events
 * stand in for the kernel scheduler, delayed work and native free callbacks. */
#include "pool_env.h"
#undef jiffies
#undef mutex_lock
#undef mutex_unlock
#undef mod_delayed_work
static unsigned long ticks = 1000, next_delay = HZ;
static int lock_depth, interrupted;
static void (*event)(void);
#define jiffies ticks
#define mutex_lock(m) assert(!(m)->unused++ && !lock_depth++)
#define mutex_unlock(m) assert(!--(m)->unused && !--lock_depth)
#define mod_delayed_work(q, w, d) ((void)(q), (void)(w), next_delay = (d))
#define DECLARE_WAIT_QUEUE_HEAD(n) unsigned int n
#define wake_up_all(q) (++*(q))
#define wait_event_interruptible_timeout(q, ready, timeout) ({ \
	long left = (timeout); \
	assert(!lock_depth && left > 0); \
	if (!(ready) && interrupted) left = -EINTR; \
	if (!(ready) && !interrupted) { \
		if (event) { unsigned int old = (q); event(); assert(old != (q)); } \
		left = (ready) ? 1 : 0; \
	} \
	left; \
})

#include "gb-ram-pool.c"

void gb_gunyah_pool_prepare(struct page *p, gfp_t flags) { assert(p->refs == 2); }
void gb_gunyah_pool_rebuild(struct page *p)
{
	assert(!p->refs);
	p->refs = 1;
	p->order = 9;
	p->mapping = NULL;
}

static struct page *pages[4];
static void free_and_collect(void)
{
	for (int i = 0; i < 4; i++) {
		bool bypass = false;
		assert(pages[i]->refs == 0);
		gb_pool_free(NULL, pages[i], NULL, 9, 0, 0, &bypass);
		assert(bypass && pages[i]->refs == 1);
	}
	gb_release_fn(&gb_release_work.work);
}

int main(void)
{
	struct mm_struct second_mm = { .mm_users = { 1 } };
	struct gh_vm prior = { &model_mm }, next = { &second_mm };
	const u64 window = GHSM_POOL_WINDOW_2048;
	u32 avail, served, held;

	assert(gb_gunyah_pool_wait(window, 0) == -EOPNOTSUPP);
	ram_pages = 7500 << 8;
	allocatable = 1024;
	max_pfn = base_pfn + ram_pages;
	next_pfn = base_pfn;
	model_map = calloc(max_pfn, sizeof(*model_map));
	assert(model_map && !model_param("2048") && !model_init());
	assert(!gb_gunyah_pool_wait(window, 0));
	assert(!gb_gunyah_pool_control(&prior, window, false, &avail, &served, &held));
	/* Full counters do not imply a free slot before population. */
	assert(avail == 1024 && gb_gunyah_pool_wait(window, 0) == -EBUSY);
	assert(gb_gunyah_pool_control(&prior, window, false, &avail, &served, &held) == -EALREADY);
	assert(gb_gunyah_pool_control(&next, window, false, &avail, &served, &held) == -EBUSY);
	assert(gb_gunyah_pool_control(&next, window, true, &avail, &served, &held) == -ENOENT);
	for (int i = 0; i < 4; i++) {
		pages[i] = gb_gunyah_pool_take(__GFP_MOVABLE | __GFP_COMP, 0, NULL);
		assert(pages[i] && pages[i]->refs == 2);
	}
	/* Exit can precede the VM-free worker by longer than the death grace.
	 * The exit worker must not abandon the still-bound owner's pages. */
	atomic_set(&model_mm.mm_users, 0);
	gb_process_exit(NULL, current);
	assert(!next_delay);
	ticks += (GH_DEATH_GRACE_SEC + 1) * HZ;
	gb_release_fn(&gb_release_work.work);
	assert(gh_pool_served() == 4 && gh_pool_held() == 1024);
	gb_gunyah_pool_vm_release(&next);
	assert(gb_bound_vm == &prior && !gb_drain_wait);
	assert(gb_gunyah_pool_wait(window, HZ) == -EBUSY);
	interrupted = 1;
	assert(gb_gunyah_pool_wait(window, HZ) == -EINTR);
	interrupted = 0;
	assert(gb_bound_vm == &prior && gh_pool_served() == 4);

	for (int i = 0; i < 4; i++)
		put_page(pages[i]); /* simulate the last external pin going away */
	next_delay = HZ;
	gb_gunyah_pool_vm_release(&prior);
	assert(!next_delay && gb_drain_wait == 1 && !gb_bound_vm);
	assert(gb_gunyah_pool_wait(window, 0) == -EBUSY);
	gb_release_fn(&gb_release_work.work);
	assert(gh_pool_released() == 4 && gh_pool_avail() == 1020);
	assert(gb_gunyah_pool_wait(window, 0) == -EBUSY);
	assert(!model_mm.grabs);
	current->mm = &second_mm;
	current->tgid++;
	assert(gb_gunyah_pool_control(&next, window, false, &avail, &served, &held) == -ENOSPC);
	assert(avail == 1020 && held == 1024 && !gb_bound_vm);
	event = free_and_collect;
	assert(!gb_gunyah_pool_wait(window, HZ));
	assert(!gb_gunyah_pool_control(&next, window, false, &avail, &served, &held));
	assert(avail == held && held == 1024 && !served && !gh_pool_released());
	atomic_set(&second_mm.mm_users, 0);
	gb_gunyah_pool_vm_release(&next);
	gb_release_fn(&gb_release_work.work);
	assert(!second_mm.grabs && !lock_depth);
	assert(gh_pool_avail_to_ext(4) == 4);
	assert(gb_gunyah_pool_wait(window, 0) == -ENOSPC);
	assert(gh_pool_avail_to_ext(1020) == 1020);
	gh_pool_teardown_table();
	free(model_map);
	puts("Pool drain and native return model passed.");
}
