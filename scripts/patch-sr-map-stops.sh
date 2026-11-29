#!/usr/bin/env bash
# 在 vm_shared_region_map_file() 内部加细粒度停点，并提供跳过 map 切换的备选路径。
#
#   用法： ./patch-sr-map-stops.sh <xnu-src>
#
# 为什么用 panic 而不是 print：
#   挂死时 loader 的 fastboot 线程一起被卡住、日志取不出来；panic 会把控制权
#   还给 loader，日志可读。所以定位挂死点必须让内核主动 panic。
#
# 停点（boot-arg miro_sr_stop=N，由 bsd_init 解析到全局 int miro_sr_stop）：
#   1 = acquire 之后
#   2 = map_file_setup 之后（各段 vm_map_enter 完成）
#   3 = vm_map_switch_to(config_map) 之后
#   4 = map_file_final 之后（含 copyin 读缓存头、seal）
#
# 备选路径（boot-arg miro_sr_noswitch=1）：
#   跳过 vm_map_switch_to + map_file_final，直接收尾。map_file_final 需要靠
#   那次切换才能 copyin 到缓存头，而切换涉及嵌套 pmap，是本移植版的可疑点。
#
# 幂等：重复运行不会重复插入。
set -uo pipefail

TREE=${1:?用法: $0 <xnu-src>}
[ -f "$TREE/osfmk/vm/vm_shared_region.c" ] || { echo "不像 xnu 树：$TREE" >&2; exit 1; }

TPL="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/work/miro_sr_map_minimal.c"
python3 - "$TREE" "$TPL" <<'PY'
import sys

tree = sys.argv[1]
tpl_path = sys.argv[2]
path = tree + '/osfmk/vm/vm_shared_region.c'
s = open(path, encoding='utf-8', errors='surrogateescape').read()

if 'miro_sr_map_minimal' not in s:
    body = open(tpl_path, encoding='utf-8').read()
    a6 = 'kern_return_t\nvm_shared_region_map_file(\n'
    assert a6 in s, '找不到 map_file 定义'
    s = s.replace(a6, body + '\n' + a6, 1)
    print('  已插入自实现映射函数')
    open(path, 'w', encoding='utf-8', errors='surrogateescape').write(s)


MARK = 'miro: map_file 细粒度停点'
if MARK in s and 'miro_sr_stop == 9' in s and 'extern int miro_sr_stop' in s:
    print('  已是目标状态:', path)
    sys.exit(0)

if 'extern int miro_sr_stop' not in s:
    head = s.find('#include <debug.h>')
    assert head > 0, '找不到 include 位置'
    s = (s[:head]
         + '/* miro: map_file 停点 —— 由 bsd_init 从 boot-arg 解析 */\n'
         + 'extern int miro_sr_stop;\n\n'
         + s[head:])

# 1) acquire 之后
a1 = ('	vm_shared_region_acquire(shared_region);\n'
      '\n'
      '	/*\n'
      '	 * Did someone race in and map this shared region already')
b1 = (a1
      + '\n	/* miro: map_file 细粒度停点 */\n'
      + '	if (miro_sr_stop == 1) {\n'
      + '		panic("miro: map stop=1 after acquire");\n'
      + '	}\n')
if 'map stop=1' not in s:
    assert a1 in s, 'acquire 锚点未找到'
    s = s.replace(a1, b1, 1)

# 2) setup 成功之后
a2 = ('	kr = vm_shared_region_map_file_setup(shared_region, sr_file_mappings_count, sr_file_mappings,\n'
      '	    &mappings_to_slide_cnt, mappings_to_slide, slid_mappings, slid_file_controls,\n'
      '	    &sfm_min_address, &sfm_max_address, &sr_map, &lowest_unnestable_addr, vmsr_num_slides);\n'
      '	if (kr != KERN_SUCCESS) {\n'
      '		goto done;\n'
      '	}\n')
b2 = (a2
      + '	if (miro_sr_stop == 2) {\n'
      + '		panic("miro: map stop=2 after setup (kr=0x%x)", kr);\n'
      + '	}\n')
if 'map stop=2' not in s:
    assert a2 in s, 'setup 锚点未找到'
    s = s.replace(a2, b2, 1)

# 3) 备选路径 + switch
a3 = ('	switch_ctx = vm_map_switch_to(shared_region->sr_config_map);\n'
      '	map_switched = true;\n')
b3 = ('	/*\n'
      '	 * miro: 备选路径。map_file_final 必须靠这次切换才能 copyin 到缓存头，\n'
      '	 * 而切换涉及嵌套 pmap，是本移植版的可疑点。\n'
      '	 * miro_sr_noswitch=1 时跳过切换与 final，直接收尾。\n'
      '	 */\n'
      '	if (miro_sr_stop == 9) {   /* 9 = 跳过 switch/final 的验证模式 */\n'
      '		shared_region->sr_uuid_copied = TRUE;\n'
      '		goto done;\n'
      '	}\n'
      '	switch_ctx = vm_map_switch_to(shared_region->sr_config_map);\n'
      '	map_switched = true;\n'
      '	if (miro_sr_stop == 3) {\n'
      '		panic("miro: map stop=3 after map switch");\n'
      '	}\n')
if 'miro_sr_stop == 9' not in s:
    assert a3 in s, 'switch 锚点未找到'
    s = s.replace(a3, b3, 1)

# 4) final 之后
a4 = ('	vm_shared_region_map_file_final(shared_region, sr_map, sfm_min_address, sfm_max_address);\n'
      '	vm_shared_region_unlock();\n')
b4 = (a4
      + '	if (miro_sr_stop == 4) {\n'
      + '		panic("miro: map stop=4 after final");\n'
      + '	}\n')
if 'map stop=4' not in s:
    assert a4 in s, 'final 锚点未找到'
    s = s.replace(a4, b4, 1)

open(path, 'w', encoding='utf-8', errors='surrogateescape').write(s)
print('  已插入停点与备选路径:', path)
PY
