#!/usr/bin/env bash
# 把「读缓存头」与「建立映射」拆成两步：bsd_init 时读，exec 时映射。
#
#   用法： ./patch-dyldmap-split.sh <xnu-src>
#
# 为什么拆：
#   实测三种位置都会挂死——
#     shared_region_check_np() 里读文件 + 映射  -> 挂死
#     bsd_init 里 lookup+建 region + 映射        -> 挂死（在 lookup 阶段）
#     vm_shared_region_enter() 里读文件 + 映射   -> 挂死（连 stop=2 都到不了）
#   而同一个 vn_rdwr 读同一个文件，放在 bsd_init 末尾**单独**执行是成功的
#   （里程碑 1 已验证）。差别在于 exec 期间持有某些锁，与文件 I/O 互等。
#
#   所以：bsd_init 阶段（I/O 可用）把文件打开、vnode 持有、头部读进内存；
#   exec 阶段只做纯内存的建表 + vm_shared_region_map_file（不碰文件系统）。
#
# 幂等：重复运行不会重复插入。
set -uo pipefail

TREE=${1:?用法: $0 <xnu-src>}
[ -f "$TREE/bsd/vm/vm_unix.c" ] || { echo "不像 xnu 树：$TREE" >&2; exit 1; }
[ -f "$TREE/osfmk/vm/vm_shared_region.c" ] || { echo "不像 xnu 树：$TREE" >&2; exit 1; }

python3 - "$TREE" <<'PY'
import sys

tree = sys.argv[1]

# ---------------------------------------------------------------- vm_unix.c
p1 = tree + '/bsd/vm/vm_unix.c'
s1 = open(p1, encoding='utf-8', errors='surrogateescape').read()
MARK1 = 'miro: 读头与映射拆成两步'

if MARK1 not in s1:
    helper = r'''/*
 * miro: 读头与映射拆成两步
 *
 * 第一步 miro_dyld_prefetch() 在 bsd_init 末尾调用（此时文件 I/O 可用）：
 *   打开缓存、持有 vnode、把头 0x1000 读进 kmem 缓冲。
 * 第二步 miro_dyld_map_cached() 在 vm_shared_region_enter() 里调用：
 *   只用内存里的头建映射表，再调 map_file —— 完全不碰文件系统。
 *
 * 这样避开「exec 期间做文件 I/O 会挂死」的问题。
 */
#define MIRO_DYLD_CACHE_PATH "System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64e"

/* 由 bsd_init 从 boot-arg 填入 */
int miro_sr_stop = 0;

static vnode_t          miro_cache_vp = NULLVP;
static unsigned char   *miro_cache_hdr = NULL;

extern kern_return_t miro_shared_region_map_file(vm_shared_region_t shared_region,
    int count, struct _sr_file_mappings *mappings);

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

int
miro_dyld_map_cached(vm_shared_region_t sr)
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

	/*
	 * 自实现映射：绕开 vm_shared_region_map_file。
	 * 实测那条路径在本移植版上必挂死（无论上下文、无论是否做文件 I/O），
	 * 它内部会 vm_map_switch_to 嵌套 pmap、并在持锁状态下 copyin。
	 * 我们只需要：把每个段按记录地址装进共享区的 submap，然后 seal。
	 */
	{
		extern kern_return_t miro_sr_map_minimal(vm_shared_region_t,
		    struct shared_file_mapping_slide_np *, int, memory_object_control_t);

		kr = miro_sr_map_minimal(sr, maps, (int)mcnt, srfm.file_control);
		printf("miro: minmap done kr=0x%x ", kr);
	}

out:
	kfree_data(maps, mcnt * sizeof(*maps));
	return (kr == KERN_SUCCESS) ? 0 : -1;
}

'''
    anchor = '/*\n * shared_region_check_np:\n'
    if anchor not in s1:
        print('  找不到 check_np 注释块', file=sys.stderr)
        sys.exit(1)
    s1 = s1.replace(anchor, helper + anchor, 1)
    open(p1, 'w', encoding='utf-8', errors='surrogateescape').write(s1)
    print('  已插入两步函数:', p1)

# ---------------------------------------------------------------- enter 调用
p2 = tree + '/osfmk/vm/vm_shared_region.c'
s2 = open(p2, encoding='utf-8', errors='surrogateescape').read()

if 'miro_dyld_map_cached' not in s2:
    a2 = '	kr = vm_shared_region_insert_placeholder(map, shared_region);\n'
    b2 = ('	/* miro: region 已由 exec 建好，这里只做纯内存的映射（不碰文件系统） */\n'
          '	{\n'
          '		extern int miro_dyld_map_cached(vm_shared_region_t);\n\n'
          '		(void)miro_dyld_map_cached(shared_region);\n'
          '	}\n\n'
          + a2)
    if a2 not in s2:
        print('  找不到 insert_placeholder 调用', file=sys.stderr)
        sys.exit(1)
    s2 = s2.replace(a2, b2, 1)
    open(p2, 'w', encoding='utf-8', errors='surrogateescape').write(s2)
    print('  已在 enter 里改为调用 map_cached:', p2)

# 旧的 map_dyld_cache_sr 调用若还在，去掉（避免两套逻辑）
if 'miro_map_dyld_cache_sr(shared_region)' in s2:
    s2 = open(p2, encoding='utf-8', errors='surrogateescape').read()
    blk = ('	/* miro: enter 里补上缓存映射 —— region 已由 exec 建好，这里只补映射 */\n'
           '	{\n'
           '		extern int miro_map_dyld_cache_sr(vm_shared_region_t);\n\n'
           '		(void)miro_map_dyld_cache_sr(shared_region);\n'
           '	}\n\n')
    if blk in s2:
        s2 = s2.replace(blk, '', 1)
        open(p2, 'w', encoding='utf-8', errors='surrogateescape').write(s2)
        print('  已移除旧 enter 调用')
PY
