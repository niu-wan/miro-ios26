#!/usr/bin/env bash
# 在 vm_shared_region_lookup() 里打印 key 与「命中已有 / 新建」，只读不写。
#
#   用法： ./patch-sr-lookup-probe.sh <xnu-src>
#
# 为什么：
#   要把 dyld 共享缓存映射进 shared region，必须让 exec 时的
#   vm_shared_region_lookup() 复用同一个 region，否则会另建一个空 region，
#   前面的映射白做。而 lookup 的匹配键是
#     (root_dir, cpu_type, cpu_subtype, is_64bit, page_shift, reslide,
#      driverkit, rsr_version)
#   这些值在 exec 路径里由 kern_exec.c 计算，root_dir 还是 p_fd.fd_rdir
#   （PID 1 首次 exec 时可能为 NULL），靠读代码猜不可靠。
#
#   所以先只打印：进 lookup 时打一遍请求键，命中/新建各打一行。
#   这一版不做任何映射，纯观测，不会影响行为。
#
# 幂等：重复运行不会重复插入。
set -uo pipefail

TREE=${1:?用法: $0 <xnu-src>}
[ -f "$TREE/osfmk/vm/vm_shared_region.c" ] || { echo "不像 xnu 树：$TREE" >&2; exit 1; }

python3 - "$TREE" <<'PY'
import sys

tree = sys.argv[1]
path = tree + '/osfmk/vm/vm_shared_region.c'
s = open(path, encoding='utf-8', errors='surrogateescape').read()

MARK = 'miro: lookup 键值探针'
if MARK in s:
    print('  已是目标状态:', path)
    sys.exit(0)

# 1) 入口打印请求键
anchor1 = '''	shared_region = NULL;
	new_shared_region = NULL;

	vm_shared_region_lock();
'''
probe1 = '''	shared_region = NULL;
	new_shared_region = NULL;

	/* miro: lookup 键值探针 —— 请求方要的是哪一套键 */
	printf("miro: sr lookup req root=%p cpu=%d sub=%d 64=%d shift=%d reslide=%d dk=%d rsr=%u\\n",
	    (void *)VM_KERNEL_ADDRPERM(root_dir), (int)cputype, (int)cpu_subtype,
	    (int)is_64bit, (int)target_page_shift, (int)reslide,
	    (int)is_driverkit, rsr_version);

	vm_shared_region_lock();
'''
if anchor1 not in s:
    print('  找不到 lookup 入口变量段', file=sys.stderr)
    sys.exit(1)
s = s.replace(anchor1, probe1, 1)

# 2) 命中时打印
anchor2 = '''				/* found a match ! */
				vm_shared_region_reference_locked(shared_region);
				goto done;'''
probe2 = '''				/* found a match ! */
				/* miro: lookup 键值探针 */
				printf("miro: sr lookup MATCH sr=%p id=%u\\n",
				    (void *)VM_KERNEL_ADDRPERM(shared_region),
				    shared_region->sr_id);
				vm_shared_region_reference_locked(shared_region);
				goto done;'''
if anchor2 not in s:
    print('  找不到 match 分支', file=sys.stderr)
    sys.exit(1)
s = s.replace(anchor2, probe2, 1)

# 3) 新建时打印
anchor3 = '''		/* still no match: use our new one */
		shared_region = new_shared_region;'''
probe3 = '''		/* still no match: use our new one */
		/* miro: lookup 键值探针 */
		printf("miro: sr lookup CREATE sr=%p\\n",
		    (void *)VM_KERNEL_ADDRPERM(new_shared_region));
		shared_region = new_shared_region;'''
if anchor3 not in s:
    print('  找不到 create 分支', file=sys.stderr)
    sys.exit(1)
s = s.replace(anchor3, probe3, 1)

open(path, 'w', encoding='utf-8', errors='surrogateescape').write(s)
print('  已插入 lookup 探针:', path)
PY
