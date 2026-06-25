#!/bin/bash
# Set up an Android (bionic) chroot on the BPI-R2 Debian rootfs to host the
# prebuilt MTK VPU blobs, and run omx_ut against /dev/Vcodec (the shim).
#
# Run as root on the device. Point IMG at the Android system partition image.
# The blobs' ELF interp is /system/bin/linker, so the chroot root must contain
# a real /system/ -> we mount the partition at $ROOT/system (NOT as $ROOT).
#
#   ./android-chroot.sh setup    # mount image + bind /dev,/proc,/sys
#   ./android-chroot.sh shell    # drop into the Android shell (interactive)
#   ./android-chroot.sh run      # run omx_ut on /mnt/sdcard/Omx/h264.264
#   ./android-chroot.sh teardown # unmount everything
set -e

IMG=${IMG:-/root/system_raw.ext4}     # copy system_raw.ext4 here (or override)
ROOT=${ROOT:-/mnt/aroot}
H264=${H264:-/root/h264.264}          # your raw Annex-B H.264 elementary stream

setup() {
	mkdir -p "$ROOT"/system "$ROOT"/dev "$ROOT"/proc "$ROOT"/sys \
		 "$ROOT"/mnt/sdcard/Omx "$ROOT"/sdcard
	mountpoint -q "$ROOT/system" || mount -o loop,rw "$IMG" "$ROOT/system"
	# bionic libs live in /system/lib; some blobs also look in /vendor/lib
	mountpoint -q "$ROOT/dev"  || mount --bind /dev  "$ROOT/dev"
	mountpoint -q "$ROOT/proc" || mount --bind /proc "$ROOT/proc"
	mountpoint -q "$ROOT/sys"  || mount --bind /sys  "$ROOT/sys"
	[ -e "$ROOT/dev/Vcodec" ] && echo "OK: /dev/Vcodec visible in chroot" \
		|| echo "WARN: /dev/Vcodec NOT in chroot (is the shim loaded?)"
	[ -f "$H264" ] && cp "$H264" "$ROOT/mnt/sdcard/Omx/h264.264" \
		|| echo "NOTE: no test clip at $H264 — put a raw Annex-B .264 there"
	echo "setup done. root=$ROOT"
}

# minimal Android env vars; start servicemanager only if omx_ut needs binder
ENV='export LD_LIBRARY_PATH=/system/lib:/vendor/lib; export PATH=/system/bin'

shell() {
	chroot "$ROOT" /system/bin/sh -c "$ENV; exec /system/bin/sh"
}

run() {
	# Try omx_ut. Arg convention is unknown — start with no args (it has
	# hardcoded default paths), then iterate. If it hangs at startup it is
	# probably blocking on binder: in another shell run `chroot $ROOT
	# /system/bin/sh -c '$ENV; servicemanager &'` then retry.
	chroot "$ROOT" /system/bin/sh -c \
		"$ENV; cd /mnt/sdcard/Omx; /system/bin/omx_ut $*; \
		 echo '--- exit '\$?' ---'; ls -l /sdcard/my.yuv 2>/dev/null"
}

# Capture the MTK libs' own error logs (they ALOG via liblog -> logd). Start
# logd, run ONE AVC decode test, dump logcat. This usually states the real
# reason "prepare" failed (buffer alloc, /dev/ion, VDEC HW init, etc.).
diag() {
	local t=${1:-OMXAVCDTest.test1}
	chroot "$ROOT" /system/bin/sh -c "$ENV; \
		mkdir -p /dev/socket /data; \
		(/system/bin/logd >/dev/null 2>&1 &) ; sleep 1; \
		logcat -c 2>/dev/null; \
		cd /mnt/sdcard/Omx; /system/bin/omx_ut --gtest_filter=$t; \
		echo '=== logcat dump ==='; logcat -d 2>/dev/null | tail -120"
}

# Syscall-level view (reliable, no logd needed). Captures the FULL strace to a
# file (-y annotates fds with their path), then extracts the decisive parts:
# the device nodes it opens, the /dev/Vcodec ioctl sequence + any failing
# ioctl/mmap, and the last syscalls before the test bails ("Fail to prepare").
trace() {
	local t=${1:-OMXAVCDTest.test1}
	local out=/tmp/omx.strace
	strace -f -y -e trace=openat,open,ioctl,mmap2,read,write,close -o "$out" \
		chroot "$ROOT" /system/bin/sh -c \
		"$ENV; cd /mnt/sdcard/Omx; /system/bin/omx_ut --gtest_filter=$t" >/dev/null 2>&1 \
		|| true   # omx_ut exits 1 on test failure; don't let set -e abort us
	echo "===== device nodes opened (Vcodec/devmap/ion/ashmem/mtk) ====="
	grep -E 'open.*(Vcodec|devmap|/dev/ion|ashmem|/dev/mtk|/dev/m4u)' "$out" || echo "(none)"
	echo; echo "===== /dev/Vcodec ioctls + every failing call (= -1) ====="
	grep -E 'Vcodec' "$out" | grep -E 'ioctl|mmap2' | head -60
	grep -E '= -1 ' "$out" | grep -vE 'pmsg0|__properties__|/vendor/lib|libmmprofile' | head -40
	echo; echo "===== last 60 syscalls before exit (failure point) ====="
	tail -60 "$out"
	echo; echo "(full trace saved at $out — grep it for more)"
}

# Run the bionic vcodec_probe harness (built with the NDK, see notes) inside the
# chroot: dlopens libvcodecdrv directly and prints what the low-level API does
# (chip-name query etc.) — bypassing OMX. Pass the binary path as $1 (default ./vcodec_probe).
probe() {
	local bin=${1:-./vcodec_probe}
	# install the libmmprofile.so stub if present (libvp9dec_sa needs it; it's
	# missing from the Android image and blocks dlopen(libvcodecdrv)).
	[ -f ./libmmprofile.so ] && cp ./libmmprofile.so "$ROOT/system/lib/libmmprofile.so" \
		&& echo "installed libmmprofile.so stub into chroot /system/lib"
	cp "$bin" "$ROOT/data/vcodec_probe" && chmod +x "$ROOT/data/vcodec_probe"
	chroot "$ROOT" /system/bin/sh -c \
		"export LD_LIBRARY_PATH=/system/lib:/vendor/lib; cd /data; ./vcodec_probe"
}

# strace the probe: shows what eVideoMemAlloc/Create actually open + which fail.
straceprobe() {
	[ -f ./libmmprofile.so ] && cp ./libmmprofile.so "$ROOT/system/lib/libmmprofile.so"
	cp "${1:-./vcodec_probe}" "$ROOT/data/vcodec_probe" && chmod +x "$ROOT/data/vcodec_probe"
	local out=/tmp/probe.strace
	strace -f -y -e trace=openat,open,ioctl,mmap2 -o "$out" \
		chroot "$ROOT" /system/bin/sh -c \
		"export LD_LIBRARY_PATH=/system/lib:/vendor/lib; cd /data; ./vcodec_probe" >/dev/null 2>&1 || true
	echo "===== device nodes opened (and failures) ====="
	grep -E 'open.*(Vcodec|devmap|/dev/ion|ashmem|m4u|/dev/mtk|/dev/M4U)' "$out" || echo "(none)"
	echo "===== all failing syscalls (minus known-harmless) ====="
	grep -E '= -1 ' "$out" | grep -vE 'pmsg0|__properties__|/vendor/lib|libmmprofile' | head -40
	echo "(full: $out)"
}

teardown() {
	for m in dev proc sys system; do
		mountpoint -q "$ROOT/$m" && umount "$ROOT/$m" || true
	done
	echo "teardown done."
}

case "${1:-}" in
	setup) setup ;;
	shell) shell ;;
	run) shift; run "$@" ;;
	diag) shift; diag "$@" ;;
	trace) shift; trace "$@" ;;
	probe) shift; probe "$@" ;;
	straceprobe) shift; straceprobe "$@" ;;
	teardown) teardown ;;
	*) echo "usage: $0 {setup|shell|run|diag|trace|probe|straceprobe|teardown}"; exit 1 ;;
esac
