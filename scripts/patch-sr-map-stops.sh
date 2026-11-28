#!/usr/bin/env bash
# 在 vm_shared_region_map_file() 内部加细粒度停点（panic），用于定位挂死阶段。
#
#   用法： ./patch-sr-map-stops.sh <xnu-src>
#
# 为什么：
#   把映射放进 shared_region_check_np() 和 bsd_init() 都会**挂死**，
#   而挂死时 loader 的 fastboot 线程一起被卡住、日志取不出来；panic 则能把
#   控制权还给 loader，日志可读。所以用 panic 做二分。
#
# 停点编号（boot-arg miro_sr_stop=N，由 bsd_init 解析到全局 int）：
#   1 = acquire 之后（尚未检查 sr_first_mapping）
#   2 = map_file_setup 成功之后（已完成各段 vm_map_enter）
#   3 = vm_map_switch_to(config_map) 之后（切到嵌套 pmap）
#   4 = map_file_final 之后（含 copyin 读缓存头、seal）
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

MARK = 'miro: map_file 细粒度停点'
if MARK in s:
    print('  已是目标状态:', path)
    sys.exit(0)

# 0) 在文件里声明全局
anchor0 = '/* miro: map_file 细粒度停点 */\n' if False else None

# 1) acquire 之后
a1 = '''	vm_shared_region_acquire(shared_region);
'''
b1 = '''	vm_shared_region_acquire(shared_region);
	/* miro: map_file 细粒度停点 */
	if (miro_sr_stop == 1) {
		panic("miro: map stop=1 after acquire");
	}
'''
assert a1 in s
s = s.replace(a1, b1, 1)

# 2) setup 成功之后
a2 = '''	kr = vm_shared_region_map_file_setup(shared_region, sr_file_mappings_count, sr_file_mappings,
	    &mappings_to_slide_cnt, mappings_to_slide, slid_mappings, slid_file_controls,
	    &sfm_min_address, &sfm_max_address, &sr_map, &lowest_unnestable_addr, vmsr_num_slides);
	if (kr != KERN_SUCCESS) {
		goto done;
	}
'''
b2 = a2 + '''	if (miro_sr_stop == 2) {
		panic("miro: map stop=2 after setup (kr=0x%x)", kr);
	}
'''
assert a2 in s
s = s.replace(a2, b2, 1)

# 3) switch 之后
a3 = '''	switch_ctx = vm_map_switch_to(shared_region->sr_config_map);
	map_switched = true;
'''
b3 = a3 + '''	if (miro_sr_stop == 3) {
		panic("miro: map stop=3 after map switch");
	}
'''
assert a3 in s
s = s.replace(a3, b3, 1)

# 4) final 之后
a4 = '''	vm_shared_region_map_file_final(shared_region, sr_map, sfm_min_address, sfm_max_address);
	vm_shared_region_unlock();
'''
b4 = '''	vm_shared_region_map_file_final(shared_region, sr_map, sfm_min_address, sfm_max_address);
	vm_shared_region_unlock();
	if (miro_sr_stop == 4) {
		panic("miro: map stop=4 after final");
	}
'''
assert a4 in s
s = s.replace(a4, b4, 1)

# 在最前面声明 extern（放在第一个 #include 之后的位置不好找，直接放文件顶部注释后）
head = s.find('#include <debug.h>')
assert head > 0
s = s[:head] + '/* miro: map_file 细粒度停点 —— 由 bsd_init 从 boot-arg 解析 */\nextern int miro_sr_stop;\n\n' + s[head:]

open(path, 'w', encoding='utf-8', errors='surrogateescape').write(s)
print('  已插入细粒度停点:', path)
PY
