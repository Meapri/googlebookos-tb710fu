/* SPDX-License-Identifier: GPL-2.0-only */
/* Runs the actual pool driver and reserve core against a modeled page map.
 * It checks sizing, admission and reporting. It is not a kernel, buddy
 * allocator, folio, firmware or VM lifecycle model.
 *
 * Usage: model RAM_MIB ALLOCATABLE_2M [gb_vm_pool_mib value]
 */
#include <assert.h>
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>

typedef uint8_t u8; typedef uint16_t u16; typedef uint32_t u32; typedef uint64_t u64;
typedef int32_t __s32; typedef uint32_t __u32; typedef uint64_t __u64;
typedef unsigned int gfp_t;
typedef struct { unsigned long bits; } nodemask_t;
#define node_isset(n, m) (((m).bits >> (n)) & 1)
#define IS_BUILTIN(x) 1
#define DECLARE_STATIC_KEY_FALSE(n) extern int n
int gb_gunyah_pool_key;
#define static_branch_enable(k) (*(k) = 1)
#define __init
#define __user
static int (*model_param)(char *);
static int (*model_init)(void);
#define early_param(n, f) \
	__attribute__((constructor)) static void model_param_set(void) { model_param = f; }
#define subsys_initcall(f) \
	__attribute__((constructor)) static void model_init_set(void) { model_init = f; }
#define READ_ONCE(x) (x)
#define WRITE_ONCE(x, v) ((x) = (v))
#define smp_store_release(p, v) (*(p) = (v))
#define pr_info(...) fprintf(stderr, __VA_ARGS__)
#define pr_warn(...) fprintf(stderr, __VA_ARGS__)
#define pr_info_ratelimited(...) pr_info(__VA_ARGS__)
#define cond_resched() ((void)0)
#define jiffies 1000UL
#define HZ 250

/* Single-threaded model: locks only need to type-check. */
typedef int raw_spinlock_t, rwlock_t;
struct mutex { int unused; };
#define DEFINE_MUTEX(n) struct mutex n
#define mutex_lock(m) ((void)(m))
#define mutex_unlock(m) ((void)(m))
#define raw_spin_lock_init(l) ((void)(l))
#define rwlock_init(l) ((void)(l))
#define raw_spin_lock_irqsave(l, f) ((void)(l), (f) = 0)
#define raw_spin_unlock_irqrestore(l, f) ((void)(l), (void)(f))
#define read_lock(l) ((void)(l))
#define read_unlock(l) ((void)(l))
#define write_lock(l) ((void)(l))
#define write_unlock(l) ((void)(l))
typedef struct { int v; } atomic_t;
#define ATOMIC_INIT(x) { x }
#define atomic_read(a) ((a)->v)
#define atomic_set(a, x) ((a)->v = (x))
static int atomic_dec_if_positive(atomic_t *a) { int n = a->v - 1; if (n >= 0) a->v = n; return n; }
struct work_struct { int unused; };
struct delayed_work { struct work_struct work; };
static int system_wq;
#define INIT_DELAYED_WORK(w, f) ((void)(w), (void)(f))
#define mod_delayed_work(q, w, d) ((void)(q), (void)(w), (void)(d))

struct mm_struct { atomic_t mm_users; int grabs; };
struct task_struct { struct mm_struct *mm; pid_t tgid; char comm[16]; };
static struct mm_struct model_mm = { .mm_users = { 1 } };
static struct task_struct model_task = { &model_mm, 4242, "crosvm" };
#define current (&model_task)
#define task_tgid_nr(t) ((t)->tgid)
#define mmgrab(m) ((m)->grabs++)
#define mmdrop(m) ((m)->grabs--)
#define strscpy(d, s, n) snprintf(d, n, "%s", s)
#define in_interrupt() 0
#define in_atomic() 0
#define irqs_disabled() 0

#define PAGE_SHIFT 12
#define GFP_KERNEL 0x1
#define __GFP_COMP 0x2
#define __GFP_ZERO 0x4
#define __GFP_NORETRY 0x8
#define __GFP_NOWARN 0x10
#define __GFP_MOVABLE 0x20
#define __GFP_DMA 0x40
#define __GFP_DMA32 0x80
#define __GFP_ACCOUNT 0x100
#define __GFP_THISNODE 0x200
#define MIGRATE_CMA 3
#define ZONE_MOVABLE 3
struct zone;
struct page { void *mapping; int refs, order; };
static struct page *model_map;
static unsigned long max_pfn, ram_pages, next_pfn;
static const unsigned long base_pfn = 0x80000;
static int allocatable, freed;
#define pfn_to_page(p) (&model_map[p])
#define page_to_pfn(p) ((unsigned long)((p) - model_map))
#define pfn_valid(p) ((p) >= base_pfn && (p) < max_pfn)
#define page_count(p) ((p)->refs)
#define set_page_count(p, n) ((p)->refs = (n))
#define get_page(p) ((p)->refs++)
#define put_page(p) ((p)->refs--)
#define PageHead(p) ((p)->order == 9)
#define PageAnon(p) 1
#define PageSwapCache(p) 0
#define compound_order(p) ((p)->order)
#define total_mapcount(p) 0
#define page_maybe_dma_pinned(p) 0
#define page_zonenum(p) ((void)(p), 0)
#define get_pageblock_migratetype(p) ((void)(p), 0)
#define totalram_pages() ram_pages
#define num_online_nodes() 1
#define node_online(n) 1
#define drain_all_pages(z) ((void)(z))
static struct page *alloc_pages(gfp_t flags, unsigned int order)
{
	struct page *page;

	assert(order == 9 && (flags & __GFP_COMP) && (flags & __GFP_ZERO));
	if (!allocatable || next_pfn + 512 > max_pfn)
		return NULL;
	allocatable--;
	page = pfn_to_page(next_pfn);
	next_pfn += 512;
	page->refs = 1;
	page->order = 9;
	return page;
}
static void __free_pages(struct page *page, unsigned int order)
{ assert(order == 9 && page->refs == 1); page->refs = 0; freed++; }
static int walk_system_ram_range(unsigned long start, unsigned long count, void *arg,
		int (*fn)(unsigned long, unsigned long, void *))
{ (void)start; (void)count; return fn(base_pfn, ram_pages, arg); }
static void *kcalloc(size_t n, size_t size, gfp_t flags) { (void)flags; return calloc(n, size); }
#define kzalloc(n, f) kcalloc(1, n, f)
#define kvzalloc(n, f) kcalloc(1, n, f)
#define kfree free
#define kvfree free
#define tracepoint_synchronize_unregister() ((void)0)
#define register_trace_android_vh_free_one_page_bypass(f, d) ((void)(f), 0)
#define unregister_trace_android_vh_free_one_page_bypass(f, d) ((void)(f))
#define register_trace_sched_process_exit(f, d) ((void)(f), 0)
static int kstrtouint(const char *s, unsigned int base, unsigned int *out)
{
	char *end;
	unsigned long v = strtoul(s, &end, base);

	if (!*s || *end || *s == '-' || v > UINT32_MAX)
		return -EINVAL;
	*out = v;
	return 0;
}
struct gh_vm { struct mm_struct *mm; };
struct file;

#include "gb-ram-pool.c"

/* Zeroing/KASAN hygiene belongs to the real page allocator. */
void gb_gunyah_pool_prepare(struct page *page, gfp_t gfp) { (void)gfp; assert(page->refs == 2); }
void gb_gunyah_pool_rebuild(struct page *page) { page->order = 9; }

int main(int argc, char **argv)
{
	static const u64 windows[] = { GHSM_POOL_WINDOW_512, GHSM_POOL_WINDOW_2048, GHSM_POOL_WINDOW_4096 };
	struct gh_vm vm = { &model_mm }, other = { &model_mm };
	u32 capacity = 0, avail = 0, served = 0, held = 0;
	u64 max_window = 0;
	int info;

	assert(argc == 3 || argc == 4);
	ram_pages = strtoul(argv[1], NULL, 10) << 8;
	allocatable = atoi(argv[2]);
	max_pfn = base_pfn + ram_pages;
	next_pfn = base_pfn;
	model_map = calloc(max_pfn, sizeof(*model_map));
	assert(model_map && model_param && model_init);
	if (argc == 4)
		assert(!model_param(argv[3]));
	assert(!model_init());

	info = gb_gunyah_pool_info(&capacity, &avail, &held, &max_window);
	printf("info=%d capacity=%u available=%u held=%u max_window=%llu", info, capacity,
	       avail, held, (unsigned long long)max_window);
	for (int i = 0; i < 3; i++) {
		int need = windows[i] >> 21, ret;

		ret = gb_gunyah_pool_control(&vm, windows[i], false, &avail, &served, &held);
		printf(" bind%d=%d", i, ret);
		if (info) {
			assert(ret == -EOPNOTSUPP);
			continue;
		}
		if (ret) {
			assert(ret == -ENOSPC && !gb_bound_vm);
			continue;
		}
		/* A binding is exclusive and exact, and never changes the report. */
		assert(gb_gunyah_pool_control(&other, windows[i], false, &avail, &served, &held) == -EBUSY);
		assert(gb_gunyah_pool_control(&vm, windows[(i + 1) % 3], true, &avail, &served, &held) == -EINVAL);
		assert(!gb_gunyah_pool_info(&capacity, &avail, &held, &max_window));
		assert(avail >= (u32)need);
		if (i == 2) {
			for (int n = 0; n < need; n++)
				assert(gb_gunyah_pool_take(__GFP_MOVABLE | __GFP_COMP, 0, NULL));
			assert(!gb_gunyah_pool_control(&vm, windows[i], true, &avail, &served, &held));
			printf(" served=%u", served);
			assert(avail + served == held);
		}
		gb_gunyah_pool_vm_release(&vm);
		assert(!gb_bound_vm);
	}
	for (int i = 0; i < 3; i++)
		assert(gb_gunyah_pool_control(&vm, windows[i] - 4096, false, &avail, &served, &held) ==
		       (info ? -EOPNOTSUPP : -EINVAL));
	printf("\n");
	free(model_map);
	return 0;
}
