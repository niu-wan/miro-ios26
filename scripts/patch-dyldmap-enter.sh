#!/usr/bin/env bash
# 在 vm_shared_region_enter() 里把 dyld 共享缓存映射进该 region。
#
#   用法： ./patch-dyldmap-enter.sh <xnu-src>
#
# 为什么改到这里：
#   在 bsd_init 里调用 vm_shared_region_lookup() 会**挂死**（连 stop=2 都到不了），
#   而同样的 lookup 在 exec 路径里是正常的（日志有 CREATE）。差别在上下文：
#   bsd_init 跑在内核线程上，exec 跑在进程上下文里（pmap/地址空间状态不同）。
#
#   vm_shared_region_enter() 正是 exec 里 lookup 之后、把 region 挂到 task 之前
#   的位置：region 已经建好（走到这里 CREATE 已成功），fsroot 也拿得到。
#   在这里补上映射，就避开了"在 bsd_init 里新建 region"这一步。
#
# 幂等：重复运行不会重复插入。
set -uo pipefail

TREE=${1:?用法: $0 <xnu-src>}
[ -f "$TREE/osfmk/vm/vm_shared_region.c" ] || { echo "不像 xnu 树：$TREE" >&2; exit 1; }
[ -f "$TREE/bsd/vm/vm_unix.c" ] || { echo "不像 xnu 树：$TREE" >&2; exit 1; }

python3 - "$TREE" <<'PY'
import sys

tree = sys.argv[1]

# ---------------------------------------------------------------- vm_unix.c
p1 = tree + '/bsd/vm/vm_unix.c'
s1 = open(p1, encoding='utf-8', errors='surrogateescape').read()
MARK1 = 'miro: 映射到指定 shared region（enter 调用）'

if MARK1 not in s1:
    helper = r'''/*
 * miro: 映射到指定 shared region（enter 调用）
 *
 * 与 bsd_init 版本的区别：region 由调用方给（exec 已经 lookup 建好），
 * 这里只做"读缓存头 -> 建映射表 -> map_file"。
 *
 * 只映射桩文件（mappingCount=1，地址 0x180000000），先验证链路。
 */
#define MIRO_DYLD_CACHE_PATH "System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e"

/* 由 bsd_init 从 boot-arg miro_sr_stop 填入 */
int miro_sr_stop = 0;

extern kern_return_t miro_shared_region_map_file(vm_shared_region_t shared_region,
    int count, struct _sr_file_mappings *mappings);

int
miro_map_dyld_cache_sr(vm_shared_region_t sr)
{
	static int attempted = 0;
	vnode_t vp = NULLVP;
	vfs_context_t ctx;
	unsigned char *hdr = NULL;
	struct shared_file_mapping_slide_np *maps = NULL;
	struct _sr_file_mappings srfm;
	uint32_t moff = 0, mcnt = 0, i;
	int err, resid = 0;
	kern_return_t kr = KERN_FAILURE;

	if (attempted || sr == NULL) {
		return -1;
	}
	attempted = 1;

	ctx = vfs_context_create(NULL);

	err = vnode_lookup(MIRO_DYLD_CACHE_PATH, 0, &vp, ctx);
	if (err != 0) {
		printf("miro: sr lookup failed (%d) ", err);
		goto out;
	}

	hdr = kalloc_data(0x1000, Z_WAITOK | Z_ZERO);
	if (hdr == NULL) {
		goto out;
	}
	err = vn_rdwr(UIO_READ, vp, (caddr_t)hdr, 0x1000, 0,
	    UIO_SYSSPACE, 0, NOCRED, &resid, NULL);
	if (err != 0) {
		printf("miro: sr read failed (%d) ", err);
		goto out;
	}

	memcpy(&moff, hdr + 0x10, 4);
	memcpy(&mcnt, hdr + 0x14, 4);
	if (mcnt == 0 || mcnt > 64 || moff + mcnt * 32 > 0x1000) {
		printf("miro: sr bad header moff=0x%x mcnt=%u ", moff, mcnt);
		goto out;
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

	memset(&srfm, 0, sizeof(srfm));
	srfm.vp = vp;
	srfm.mappings_count = mcnt;
	srfm.mappings = maps;
	srfm.slide = 0;
	srfm.file_control = ubc_getobject(vp, UBC_HOLDOBJECT);
	if (srfm.file_control == MEMORY_OBJECT_CONTROL_NULL) {
		printf("miro: sr no memory object ");
		goto out;
	}

	printf("miro: sr map start mcnt=%u ", mcnt);
	kr = miro_shared_region_map_file(sr, 1, &srfm);
	printf("miro: sr map done kr=0x%x ", kr);

out:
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

'''
    anchor = '/*\n * shared_region_check_np:\n'
    if anchor not in s1:
        print('  找不到 check_np 注释块', file=sys.stderr)
        sys.exit(1)
    s1 = s1.replace(anchor, helper + anchor, 1)
    open(p1, 'w', encoding='utf-8', errors='surrogateescape').write(s1)
    print('  已插入映射函数:', p1)
else:
    print('  映射函数已是目标状态')

# ---------------------------------------------------------------- enter 里调用
p2 = tree + '/osfmk/vm/vm_shared_region.c'
s2 = open(p2, encoding='utf-8', errors='surrogateescape').read()
MARK2 = 'miro: enter 里补上缓存映射'

if MARK2 in s2:
    print('  enter 钩子已是目标状态')
    sys.exit(0)

a2 = '''	kr = vm_shared_region_insert_placeholder(map, shared_region);
'''
b2 = '''	/* miro: enter 里补上缓存映射 —— region 已由 exec 建好，这里只补映射 */
	{
		extern int miro_map_dyld_cache_sr(vm_shared_region_t);

		(void)miro_map_dyld_cache_sr(shared_region);
	}

	kr = vm_shared_region_insert_placeholder(map, shared_region);
'''
if a2 not in s2:
    print('  找不到 insert_placeholder 调用', file=sys.stderr)
    sys.exit(1)
s2 = s2.replace(a2, b2, 1)
open(p2, 'w', encoding='utf-8', errors='surrogateescape').write(s2)
print('  已在 enter 里插入钩子:', p2)
PY
