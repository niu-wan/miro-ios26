#!/usr/bin/env bash
# 给 BSD 侧提供一个映射 shared region 的包装函数（只加包装，暂不调用）。
#
#   用法： ./patch-dyldmap-apply.sh <xnu-src>
#
# 现状说明（2026-11-28）：
#   把 mapping 放在 shared_region_check_np() 里会让内核**死锁**
#   —— fastboot 全线超时，只能长按电源硬重启，且拿不到日志。
#   而同样的 vn_rdwr 读同一个文件，放在 bsd_init() 里完全正常（里程碑 1 已验证）。
#   所以问题在调用时机，不在代码。
#
#   因此先退回「纯观测」：用 patch-sr-lookup-probe.sh 打出 lookup 的真实键值，
#   确定 region 复用条件之后，再把映射挪到安全位置（bsd_init）去调用。
#   这个包装函数先留着，届时直接复用。
#
# 幂等：重复运行不会重复插入。
set -uo pipefail

TREE=${1:?用法: $0 <xnu-src>}
[ -f "$TREE/bsd/vm/vm_unix.c" ] || { echo "不像 xnu 树：$TREE" >&2; exit 1; }
[ -f "$TREE/osfmk/vm/vm_shared_region.c" ] || { echo "不像 xnu 树：$TREE" >&2; exit 1; }

python3 - "$TREE" <<'PY'
import sys

tree = sys.argv[1]

# ---------------------------------------------------------------- 1) 包装函数
p1 = tree + '/osfmk/vm/vm_shared_region.c'
s1 = open(p1, encoding='utf-8', errors='surrogateescape').read()
MARK1 = 'miro: 给 BSD 侧用的 mapping 包装'

if MARK1 not in s1:
    anchor1 = '''static void
vm_shared_region_release(vm_shared_region_t shared_region)
{
	vm_shared_region_lock();
	assert(shared_region->sr_mapping_in_progress == current_thread());
	shared_region->sr_mapping_in_progress = THREAD_NULL;
	vm_shared_region_wakeup((event_t) &shared_region->sr_mapping_in_progress);
	vm_shared_region_unlock();
}
'''
    assert anchor1 in s1, 'vm_shared_region_release 形式变了'

    wrapper = anchor1 + '''
/*
 * miro: 给 BSD 侧用的 mapping 包装
 *
 * vm_shared_region_map_file() 要求 sr_mapping_in_progress == current_thread()，
 * 而那套 acquire/release 是本文件里的 static 函数。BSD 侧（bsd_init / check_np）
 * 够不着，所以在这里包一层。
 */
kern_return_t
miro_shared_region_map_file(vm_shared_region_t shared_region,
    int count, struct _sr_file_mappings *mappings)
{
	kern_return_t kr;

	vm_shared_region_acquire(shared_region);
	kr = vm_shared_region_map_file(shared_region, count, mappings);
	vm_shared_region_release(shared_region);
	return kr;
}
'''
    s1 = s1.replace(anchor1, wrapper, 1)
    open(p1, 'w', encoding='utf-8', errors='surrogateescape').write(s1)
    print('  已加 wrapper:', p1)
else:
    print('  wrapper 已是目标状态')


# ---------------------------------------------------------------- 2) 早期映射
p2 = tree + '/bsd/vm/vm_unix.c'
s2 = open(p2, encoding='utf-8', errors='surrogateescape').read()
MARK2 = 'miro: 早期映射 dyld 缓存（bsd_init 调用）'

if MARK2 in s2:
    print('  早期映射已是目标状态')
    sys.exit(0)

helper = r"""/*
 * miro: 早期映射 dyld 缓存（bsd_init 调用）
 *
 * 实测 shared_region_lookup 在 exec 时的键是：
 *   root=0 cpu=ARM64 sub=2(ARM64E) 64=1 shift=14 reslide=0 dk=0 rsr=0
 * 注意 root_dir 是 NULL 而不是 rootvnode。
 *
 * 这里用完全相同的键先把 region 建出来并把缓存映射进去；
 * 随后 exec 的 lookup 会命中复用，dyld 的 check_np 就能拿到有效地址。
 *
 * 放在 bsd_init 而不是 check_np：同样读文件的代码在 bsd_init 里正常，
 * 在 check_np 里会死锁（已实测，fastboot 全线超时）。
 */
#define MIRO_DYLD_CACHE_PATH "System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e"

/* miro: 由 bsd_init 从 boot-arg miro_sr_stop 填入，供 vm_shared_region.c 的停点使用 */
int miro_sr_stop = 0;

extern kern_return_t miro_shared_region_map_file(vm_shared_region_t shared_region,
    int count, struct _sr_file_mappings *mappings);

int
miro_dyld_map_early(void)
{
	vnode_t vp = NULLVP;
	vfs_context_t ctx;
	unsigned char *hdr = NULL;
	struct shared_file_mapping_slide_np *maps = NULL;
	struct _sr_file_mappings srfm;
	vm_shared_region_t sr = NULL;
	uint32_t moff = 0, mcnt = 0, i;
	int err, resid = 0;
	kern_return_t kr = KERN_FAILURE;
	int stop = 0;

	/*
	 * miro_stop=N：在指定阶段主动 panic，用于二分定位。
	 * 挂死时读不到日志（loader 的 fastboot 线程一起被卡住），而 panic
	 * 会把控制权还给 loader，日志就能取出来。
	 *   1 = 读完头之后   2 = lookup 建出 region 之后   3 = map 之后
	 */
	PE_parse_boot_argn("miro_stop", &stop, sizeof(stop));

	ctx = vfs_context_create(NULL);

	err = vnode_lookup(MIRO_DYLD_CACHE_PATH, 0, &vp, ctx);
	if (err != 0) {
		printf("miro: early lookup failed (%d)\n", err);
		goto out;
	}

	hdr = kalloc_data(0x1000, Z_WAITOK | Z_ZERO);
	if (hdr == NULL) {
		goto out;
	}
	err = vn_rdwr(UIO_READ, vp, (caddr_t)hdr, 0x1000, 0,
	    UIO_SYSSPACE, 0, NOCRED, &resid, NULL);
	if (err != 0) {
		printf("miro: early read failed (%d)\n", err);
		goto out;
	}

	memcpy(&moff, hdr + 0x10, 4);
	memcpy(&mcnt, hdr + 0x14, 4);
	if (mcnt == 0 || mcnt > 64 || moff + mcnt * 32 > 0x1000) {
		printf("miro: early bad header moff=0x%x mcnt=%u\n", moff, mcnt);
		goto out;
	}

	if (stop == 1) {
		panic("miro: stop=1 after header read (mcnt=%u)", mcnt);
	}

	maps = kalloc_data(mcnt * sizeof(*maps), Z_WAITOK | Z_ZERO);
	if (maps == NULL) {
		goto out;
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

	sr = vm_shared_region_lookup(NULL, CPU_TYPE_ARM64,
	    (cpu_subtype_t)CPU_SUBTYPE_ARM64E, TRUE, PAGE_SHIFT,
	    FALSE, FALSE, 0);
	printf("miro: early sr=%p shift=%d\n", (void *)VM_KERNEL_ADDRPERM(sr), PAGE_SHIFT);
	if (sr == NULL) {
		goto out;
	}
	if (stop == 2) {
		panic("miro: stop=2 after lookup (sr set)");
	}

	memset(&srfm, 0, sizeof(srfm));
	srfm.vp = vp;
	srfm.mappings_count = mcnt;
	srfm.mappings = maps;
	srfm.slide = 0;
	srfm.file_control = ubc_getobject(vp, UBC_HOLDOBJECT);
	if (srfm.file_control == MEMORY_OBJECT_CONTROL_NULL) {
		printf("miro: early no memory object\n");
		goto out;
	}

	kr = miro_shared_region_map_file(sr, 1, &srfm);
	printf("miro: early map %u mapping(s) @0x%llx -> kr=0x%x\n",
	    mcnt, (unsigned long long)maps[0].sms_address, kr);
	if (stop == 3) {
		panic("miro: stop=3 after map (kr=0x%x)", kr);
	}

out:
	if (sr != NULL) {
		vm_shared_region_deallocate(sr);
	}
	if (maps != NULL) {
		kfree_data(maps, mcnt * sizeof(*maps));
	}
	if (hdr != NULL) {
		kfree_data(hdr, 0x1000);
	}
	if (vp != NULL) {
		vnode_put(vp);
	}
	vfs_context_rele(ctx);
	return (kr == KERN_SUCCESS) ? 0 : -1;
}

"""

anchor2 = '/*\n * shared_region_check_np:\n'
if anchor2 not in s2:
    print('  找不到 check_np 注释块', file=sys.stderr)
    sys.exit(1)
s2 = s2.replace(anchor2, helper + anchor2, 1)
open(p2, 'w', encoding='utf-8', errors='surrogateescape').write(s2)
print('  已插入早期映射函数:', p2)
PY
