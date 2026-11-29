#!/bin/bash
# Build XNU for redwood on Linux. Extra make args are passed through.
source "$(dirname "${BASH_SOURCE[0]}")/xnu-env.sh"
# 应用内核侧补丁（脚本都在 scripts/ 下，幂等）。
# 放在这里而不是 .github/workflows/ 里：改 workflow 文件需要 token 额外的
# Workflows: Read and write 权限，改这个脚本只要 Contents。
# 必须在 cd 之前取绝对路径：BASH_SOURCE 是相对的，cd 之后 dirname 会指错。
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$XNU_SRC" || exit 1
for p in patch-init-envp.sh patch-lookup-probe.sh patch-shared-region-einval.sh patch-dyldmap-probe.sh patch-dyldmap-apply.sh patch-sr-lookup-probe.sh patch-sr-map-stops.sh patch-dyldmap-split.sh; do
	if [ -f "$REPO_DIR/scripts/$p" ]; then
		bash "$REPO_DIR/scripts/$p" "$XNU_SRC" || exit 1
	fi
done
# The Wi-Fi driver's object is linked into the kernel when it is there; make does not see it change, so the linked
# kernel is thrown away when it has. redwood's is ath11k (tools/mk-ath11k.sh, WCN6750), dada's is ath12k
# (tools/mk-ath12k.sh, peach); each build has at most one.
LX=$XNUDEPS/build/ath11k/out/ath11k.o
[ -f "$LX" ] || LX=$XNUDEPS/build/ath12k/out/ath12k.o
# The objects of arm64 and arm64e builds land in the same directory (the machine configuration, not
# the architecture, names it), and make cannot tell them apart: start over when the architecture
# changes. The kernel's own static libraries (xnu-deps/setup.sh) need the same architecture; see
# xnu-deps/setup.sh --rebuild-libs.
ARCHSTAMP=BUILD/obj/redwood-arch
if [ -d BUILD/obj ] && [ "$(cat $ARCHSTAMP 2>/dev/null)" != "${XNU_ARCH:-arm64}" ]; then
	echo "xnu-build.sh: architecture changed to ${XNU_ARCH:-arm64}: discarding BUILD/obj"
	rm -rf BUILD/obj
fi
mkdir -p BUILD/obj && echo "${XNU_ARCH:-arm64}" > $ARCHSTAMP
STAMP=BUILD/obj/redwood-objects
if [ -f "$LX" ]; then now="$LX $(stat -c %Y "$LX" 2>/dev/null || stat -f %m "$LX")"; else LX= now=; fi
if [ -d BUILD/obj ] && [ "$(cat $STAMP 2>/dev/null)" != "$now" ]; then
	rm -f BUILD/obj/*/mach.*.unstripped
	echo "$now" > $STAMP
fi
# The build tools of SETUP/ are compiled for this machine: on Linux with glibc stand-ins for BSD
# and Mach calls, on macOS against the system's own headers.
if [ -n "$XNU_HOST_DARWIN" ]; then
	HOSTCC="clang -I$XNUDEPS/hostinc-darwin -Wno-unused-command-line-argument"
else
	HOSTCC="clang -include $XNUDEPS/hostinc/hostcompat.h -I$XNUDEPS/hostinc -Wno-unused-command-line-argument -Wno-error=implicit-function-declaration"
fi
exec make REDWOOD_OBJECTS="$LX" SDKROOT=iphoneos ARCH_CONFIGS=ARM64 MACHINE_CONFIGS=${MACHINE:-BCM2837} KERNEL_CONFIGS=DEVELOPMENT \
  ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG=${XNU_ARCH:-arm64} BUILD_WERROR=0 BUILD_LTO=0 DO_CTFMERGE=0 BUILD_DSYM=0 \
  HOST_CC="$HOSTCC" HOST_FLEX=flex HOST_BISON=bison HOST_GM4=m4 CC=xnu-clang CXX=xnu-clang++ LOGCOLORS=n "$@"
