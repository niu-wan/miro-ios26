/*
 * miro: 自实现映射
 *
 * 绕开 vm_shared_region_map_file：实测那条路径在本移植版上必挂死
 * （内部会 vm_map_switch_to 嵌套 pmap，并在持锁状态下 copyin）。
 * 这里只做三件事：把每段按记录地址装进共享区 submap、置 slide=0、seal。
 *
 * 放在本文件（osfmk/vm/vm_shared_region.c）而不是 BSD 层，因为要用到
 * vm_shared_region 的内部字段与 vm_map_enter / vm_object 接口。
 */
extern int miro_sr_stop;

kern_return_t
miro_sr_map_minimal(vm_shared_region_t sr, vm_map_t target,
    struct shared_file_mapping_slide_np *maps, int count,
    memory_object_control_t fc)
{
	vm_map_t sr_map;
	vm_object_t obj;
	vm_map_kernel_flags_t vf = {};
	mach_vm_offset_t addr;
	vm_map_offset_t pmask;
	kern_return_t kr = KERN_SUCCESS;
	int i;

	/* target 非空时直接映射进任务地址空间（绝对地址），绕开共享区 submap */
	sr_map = (target != VM_MAP_NULL) ? target : vm_shared_region_vm_map(sr);
	obj = memory_object_control_to_vm_object(fc);
	pmask = VM_MAP_PAGE_MASK(sr_map);
	printf("miro: smap min=0x%llx max=0x%llx ",
	    (unsigned long long)vm_map_min(sr_map),
	    (unsigned long long)vm_map_max(sr_map));
	printf("miro: minmap mcnt=%d smap=%p obj=%p ", count,
	    (void *)VM_KERNEL_ADDRPERM(sr_map), (void *)VM_KERNEL_ADDRPERM(obj));
	if (obj == VM_OBJECT_NULL) {
		return KERN_FAILURE;
	}
	for (i = 0; i < count; i++) {
		addr = (target != VM_MAP_NULL)
		    ? maps[i].sms_address
		    : maps[i].sms_address - sr->sr_base_address;
		kr = vm_map_enter(sr_map, &addr,
		    vm_map_round_page(maps[i].sms_size, pmask),
		    0, vf, obj,
		    vm_map_round_page(maps[i].sms_file_offset, pmask),
		    FALSE,
		    maps[i].sms_init_prot & VM_PROT_ALL,
		    maps[i].sms_max_prot & VM_PROT_ALL,
		    VM_INHERIT_DEFAULT);
		printf("miro: enter[%d]@0x%llx kr=0x%x ", i,
		    (unsigned long long)addr, kr);
		if (kr != KERN_SUCCESS) {
			break;
		}
		if (sr->sr_first_mapping == (mach_vm_offset_t)-1) {
			/* check_np 返回 base + first_mapping；直映射时我们希望它等于 base */
			sr->sr_first_mapping = (target != VM_MAP_NULL) ? 0 : addr;
		}
	}
	printf("miro: base=0x%llx first=0x%llx ",
	    (unsigned long long)sr->sr_base_address,
	    (unsigned long long)sr->sr_first_mapping);

	if (kr == KERN_SUCCESS && miro_sr_stop != 6) {
		sr->sr_slide = 0;
		vm_shared_region_seal(sr);
		printf("miro: sealed first=0x%llx base=0x%llx ",
		    (unsigned long long)sr->sr_first_mapping,
		    (unsigned long long)sr->sr_base_address);
	}
	return kr;
}
