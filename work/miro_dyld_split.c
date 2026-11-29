#include <kern/thread_call.h>

/*
 * miro: dyld 共享缓存的两阶段装载
 *
 * 一、miro_dyld_prefetch()  —— bsd_init 末尾调用（此时文件 I/O 可用）：
 *     打开缓存、持有 vnode、把头 0x1000 读进 kmem 缓冲。
 *     之所以要预读：exec 期间做文件 I/O 会和它持有的锁互等（实测挂死）。
 *
 * 二、miro_dyld_map_cached() —— vm_shared_region_enter() 里调用（exec）：
 *     只用内存里的头建映射表，再交给 osfmk 侧的 miro_sr_map_minimal()
 *     装进共享区。全程不碰文件系统。
 *
 * 三、看门狗：危险调用前后 arm/disarm 一个 5 秒定时器，超时主动 panic。
 *     挂死时 loader 的 fastboot 线程会被一起卡住、日志永远取不出来；
 *     而 panic 会把控制权还给 loader，日志可读、设备自动重启。
 *     这条不是调试手段，是本移植版必须的观测基础设施。
 */
#define MIRO_DYLD_CACHE_PATH "System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e"

/* 由 bsd_init 从 boot-arg miro_sr_stop 填入 */
int miro_sr_stop = 0;

static vnode_t          miro_cache_vp = NULLVP;
static unsigned char   *miro_cache_hdr = NULL;
static thread_call_t    miro_wdt_call = NULL;

extern kern_return_t miro_shared_region_map_file(vm_shared_region_t shared_region,
    int count, struct _sr_file_mappings *mappings);
extern kern_return_t miro_sr_map_minimal(vm_shared_region_t sr, vm_map_t target,
    struct shared_file_mapping_slide_np *maps, int count,
    memory_object_control_t fc);

static void
miro_wdt_fire(__unused thread_call_param_t p0, __unused thread_call_param_t p1)
{
	panic("miro: mapping watchdog timeout (hang in shared-region map path)");
}

void
miro_wdt_arm(void)
{
	if (miro_wdt_call == NULL) {
		miro_wdt_call = thread_call_allocate((thread_call_func_t)miro_wdt_fire, NULL);
	}
	if (miro_wdt_call != NULL) {
		thread_call_enter_delayed(miro_wdt_call, 5 * 1000000ULL);
	}
}

void
miro_wdt_disarm(void)
{
	if (miro_wdt_call != NULL) {
		thread_call_cancel(miro_wdt_call);
	}
}

int
miro_dyld_prefetch(void)
{
	vfs_context_t ctx;
	int err;
	int resid = 0;

	if (miro_cache_hdr != NULL) {
		return 0;
	}

	ctx = vfs_context_create(NULL);

	err = vnode_lookup(MIRO_DYLD_CACHE_PATH, 0, &miro_cache_vp, ctx);
	if (err != 0) {
		printf("miro: prefetch lookup failed (%d) ", err);
		vfs_context_rele(ctx);
		return -1;
	}

	miro_cache_hdr = kalloc_data(0x1000, Z_WAITOK | Z_ZERO);
	if (miro_cache_hdr == NULL) {
		vnode_put(miro_cache_vp);
		miro_cache_vp = NULLVP;
		vfs_context_rele(ctx);
		return -1;
	}

	err = vn_rdwr(UIO_READ, miro_cache_vp, (caddr_t)miro_cache_hdr, 0x1000, 0,
	    UIO_SYSSPACE, 0, NOCRED, &resid, NULL);
	if (err != 0) {
		printf("miro: prefetch read failed (%d) ", err);
		kfree_data(miro_cache_hdr, 0x1000);
		miro_cache_hdr = NULL;
		vnode_put(miro_cache_vp);
		miro_cache_vp = NULLVP;
		vfs_context_rele(ctx);
		return -1;
	}

	printf("miro: prefetch ok vp=%p ", (void *)VM_KERNEL_ADDRPERM(miro_cache_vp));

	vfs_context_rele(ctx);
	return 0;
}

int miro_direct_mapped = 0;
static int miro_map_from_check_np = 0;

int
miro_dyld_map_cached(vm_shared_region_t sr, vm_map_t target)
{
	static int attempted = 0;
	unsigned char *hdr;
	struct shared_file_mapping_slide_np *maps = NULL;
	struct _sr_file_mappings srfm;
	uint32_t moff = 0, mcnt = 0, i;
	kern_return_t kr = KERN_FAILURE;

	if (attempted || sr == NULL || miro_cache_hdr == NULL) {
		return -1;
	}
	attempted = 1;

	hdr = miro_cache_hdr;

	if (miro_sr_stop == 1) {
		panic("miro: enter stop=1 before build maps");
	}

	memcpy(&moff, hdr + 0x10, 4);
	memcpy(&mcnt, hdr + 0x14, 4);
	if (mcnt == 0 || mcnt > 64 || moff + mcnt * 32 > 0x1000) {
		printf("miro: map bad header moff=0x%x mcnt=%u ", moff, mcnt);
		return -1;
	}

	maps = kalloc_data(mcnt * sizeof(*maps), Z_WAITOK | Z_ZERO);
	if (maps == NULL) {
		return -1;
	}
	for (i = 0; i < mcnt; i++) {
		const unsigned char *e = hdr + moff + i * 32;
		uint64_t a, sz, fo;
		uint32_t mp, ip;

		memcpy(&a, e, 8);
		memcpy(&sz, e + 8, 8);
		memcpy(&fo, e + 16, 8);
		memcpy(&mp, e + 24, 4);
		memcpy(&ip, e + 28, 4);

		maps[i].sms_address = a;
		maps[i].sms_size = sz;
		maps[i].sms_file_offset = fo;
		maps[i].sms_max_prot = mp;
		maps[i].sms_init_prot = ip;
	}

	memset(&srfm, 0, sizeof(srfm));
	srfm.vp = miro_cache_vp;
	srfm.mappings_count = mcnt;
	srfm.mappings = maps;
	srfm.slide = 0;
	srfm.file_control = ubc_getobject(miro_cache_vp, UBC_HOLDOBJECT);
	if (srfm.file_control == MEMORY_OBJECT_CONTROL_NULL) {
		printf("miro: map no memory object ");
		goto out;
	}

	printf("miro: map start mcnt=%u ", mcnt);

	if (miro_sr_stop == 5) {
		kr = miro_shared_region_map_file(sr, 1, &srfm);
		printf("miro: map_file done kr=0x%x ", kr);
	} else {
		kr = miro_sr_map_minimal(sr, target, maps, (int)mcnt, srfm.file_control);
		printf("miro: minmap done kr=0x%x ", kr);
		if (kr == KERN_SUCCESS && target != VM_MAP_NULL) {
			miro_direct_mapped = 1;
		}
	}

out:
	kfree_data(maps, mcnt * sizeof(*maps));
	return (kr == KERN_SUCCESS) ? 0 : -1;
}
