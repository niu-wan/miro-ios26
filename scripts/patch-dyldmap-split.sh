#!/usr/bin/env bash
# 装入 dyld 共享缓存的两阶段代码，并在 vm_shared_region_enter() 里触发映射。
#
#   用法： ./patch-dyldmap-split.sh <xnu-src>
#
# 代码本身放在 work/miro_dyld_split.c，本脚本只负责插入。
# 这么做是因为：把大段 C 内联进 shell+python 的三重引号里，反复被反斜杠和
# 引号搞坏（已经为此浪费过编译轮次）。模板是纯文本，不会有这个问题。
#
# 两阶段的原因：
#   实测在 exec 期间做文件 I/O 会和持有的锁互等（挂死）；而 bsd_init 末尾
#   单独读同一个文件是正常的（里程碑 1）。所以把"读头"放 bsd_init，
#   "建映射"放 exec，中间不碰文件系统。
#
# 幂等：重复运行不会重复插入。
set -uo pipefail

TREE=${1:?用法: $0 <xnu-src>}
ROOT=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
TPL=$ROOT/work/miro_dyld_split.c

[ -f "$TREE/bsd/vm/vm_unix.c" ] || { echo "不像 xnu 树：$TREE" >&2; exit 1; }
[ -f "$TREE/osfmk/vm/vm_shared_region.c" ] || { echo "不像 xnu 树：$TREE" >&2; exit 1; }
[ -f "$TPL" ] || { echo "缺模板：$TPL" >&2; exit 1; }

python3 - "$TREE" "$TPL" <<'PY'
import sys

tree = sys.argv[1]
tpl = sys.argv[2]

p1 = tree + '/bsd/vm/vm_unix.c'
s1 = open(p1, encoding='utf-8', errors='surrogateescape').read()

if 'miro_dyld_prefetch' not in s1:
    body = open(tpl, encoding='utf-8').read()
    anchor = '/*\n * shared_region_check_np:\n'
    if anchor not in s1:
        print('  找不到 check_np 注释块', file=sys.stderr)
        sys.exit(1)
    s1 = s1.replace(anchor, body + '\n' + anchor, 1)
    open(p1, 'w', encoding='utf-8', errors='surrogateescape').write(s1)
    print('  已插入两阶段装载代码:', p1)
else:
    print('  两阶段代码已是目标状态')

p2 = tree + '/osfmk/vm/vm_shared_region.c'
s2 = open(p2, encoding='utf-8', errors='surrogateescape').read()

if 'miro_dyld_map_cached' not in s2:
    a2 = '	kr = vm_shared_region_insert_placeholder(map, shared_region);\n'
    b2 = a2   # 直映射改到 check_np 里做（enter 期间 map 被 exec 锁住）
    if a2 not in s2:
        print('  找不到 insert_placeholder 调用', file=sys.stderr)
        sys.exit(1)
    s2 = s2.replace(a2, b2, 1)
    open(p2, 'w', encoding='utf-8', errors='surrogateescape').write(s2)
    print('  已在 enter 里插入钩子:', p2)
else:
    print('  enter 钩子已是目标状态')

# ---------------------------------------------------------------- check_np 跳过 update_task
p3 = tree + '/bsd/vm/vm_unix.c'
s3 = open(p3, encoding='utf-8', errors='surrogateescape').read()

skip_anchor = '\t\t\tif (error == 0) {\n\t\t\t\t/* Insert the shared region submap'
call_anchor = '\t\t\tkr = vm_shared_region_start_address(shared_region, &start_address);\n\t\t\tif (kr != KERN_SUCCESS) {'
if 'miro_dyld_map_cached(shared_region, current_map())' not in s3 and call_anchor in s3:
    s3 = s3.replace(call_anchor,
        '\t\t\tkr = vm_shared_region_start_address(shared_region, &start_address);\n'
        '\t\t\tif (kr != KERN_SUCCESS && !miro_map_from_check_np) {\n'
        '\t\t\t\textern int miro_dyld_map_cached(vm_shared_region_t, vm_map_t);\n'
        '\t\t\t\textern void miro_wdt_arm(void);\n'
        '\t\t\t\textern void miro_wdt_disarm(void);\n\n'
        '\t\t\t\t/* 在这里直映射：current_map() 未被 exec 锁住 */\n'
        '\t\t\t\tmiro_map_from_check_np = 1;\n'
        '\t\t\t\tmiro_wdt_arm();\n'
        '\t\t\t\t(void)miro_dyld_map_cached(shared_region, current_map());\n'
        '\t\t\t\tmiro_wdt_disarm();\n'
        '\t\t\t\tkr = vm_shared_region_start_address(shared_region, &start_address);\n'
        '\t\t\t}\n'
        '\t\t\tif (kr != KERN_SUCCESS) {', 1)
    if 'static int miro_map_from_check_np' not in s3:
        s3 = s3.replace('extern int miro_direct_mapped;',
                        'extern int miro_direct_mapped;\nstatic int miro_map_from_check_np;', 1)
    open(p3, 'w', encoding='utf-8', errors='surrogateescape').write(s3)
    print('  check_np 已加直映射调用')

if 'skip check_np' not in s3 and skip_anchor in s3:
    s3 = s3.replace(skip_anchor,
                    '\t\t\t/* skip check_np: 直映射到任务地址空间时不经共享区 submap */\n'
                    '\t\t\tif (error == 0 && !miro_direct_mapped) {\n'
                    '\t\t\t\t/* Insert the shared region submap', 1)
    if 'extern int miro_direct_mapped;' not in s3:
        s3 = s3.replace('\n/*\n * shared_region_check_np:',
                        '\nextern int miro_direct_mapped;\n\n/*\n * shared_region_check_np:', 1)
    open(p3, 'w', encoding='utf-8', errors='surrogateescape').write(s3)
    print('  check_np 已改为直映射时跳过 update_task')
else:
    print('  check_np 跳过逻辑已存在或锚点未命中')
PY
