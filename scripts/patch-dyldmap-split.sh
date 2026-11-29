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
    b2 = ('	/* miro: region 已由 exec 建好，这里只做纯内存映射（不碰文件系统）。\n'
          '	 * 看门狗同时覆盖 insert_placeholder —— 挂死时能拿到最后一条打印。 */\n'
          '	{\n'
          '		extern int miro_dyld_map_cached(vm_shared_region_t);\n'
          '		extern void miro_wdt_arm(void);\n'
          '		extern void miro_wdt_disarm(void);\n\n'
          '		miro_wdt_arm();\n'
          '		(void)miro_dyld_map_cached(shared_region);\n'
          + a2 +
          '		miro_wdt_disarm();\n'
          '	}\n')
    if a2 not in s2:
        print('  找不到 insert_placeholder 调用', file=sys.stderr)
        sys.exit(1)
    s2 = s2.replace(a2, b2, 1)
    open(p2, 'w', encoding='utf-8', errors='surrogateescape').write(s2)
    print('  已在 enter 里插入钩子:', p2)
else:
    print('  enter 钩子已是目标状态')
PY
