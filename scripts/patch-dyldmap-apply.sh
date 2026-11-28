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


PY
