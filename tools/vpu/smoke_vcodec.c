// SPDX-License-Identifier: GPL-2.0
/*
 * smoke_vcodec — go/no-go test for the MT7623 mtk-vcodec-shim driver.
 *
 * Opens /dev/Vcodec, mmaps the VDEC register banks (same as libvcodec_utility.so
 * does), and dumps a few words. This validates, before touching the OMX blobs:
 *   1. /dev/Vcodec exists and is openable;
 *   2. the shim's mmap allow-list works (remap_pfn_range succeeds);
 *   3. the VDEC block actually RESPONDS on the bus -> i.e. larb1/VDEC is powered
 *      and the vdec clocks are on. This is the VPU analogue of lima's "gpmmu dte
 *      write test": all-zero / all-0xffffffff reads mean the block is dark.
 *
 * Build (on the BPI-R2 Debian rootfs):   gcc -O2 -o smoke_vcodec smoke_vcodec.c
 * Or cross:  arm-linux-gnueabihf-gcc -O2 -o smoke_vcodec smoke_vcodec.c
 * Run as root:  ./smoke_vcodec
 */
#include <stdio.h>
#include <stdint.h>
#include <fcntl.h>
#include <unistd.h>
#include <string.h>
#include <errno.h>
#include <sys/mman.h>

#define VDEC_SYS_PA  0x16000000UL   /* vdecsys / clock-gating syscon */
#define VDEC_BLK_PA  0x16020000UL   /* VDEC codec block (MISC/VLD/...) */
#define MAP_LEN      0x1000UL

static int dump(int fd, unsigned long pa, const char *name, int words)
{
	volatile uint32_t *p = mmap(NULL, MAP_LEN, PROT_READ | PROT_WRITE,
				    MAP_SHARED, fd, pa);
	int i, allzero = 1, allff = 1;

	if (p == MAP_FAILED) {
		printf("[%-9s] mmap(0x%08lx) FAILED: %s\n",
		       name, pa, strerror(errno));
		return -1;
	}
	printf("[%-9s] mmap 0x%08lx OK -> %d words:\n", name, pa, words);
	for (i = 0; i < words; i++) {
		uint32_t v = p[i];

		if (v != 0x00000000)  allzero = 0;
		if (v != 0xffffffff)  allff = 0;
		printf("    +0x%02x: 0x%08x\n", i * 4, v);
	}
	if (allzero)
		printf("    => ALL ZERO: block likely UNPOWERED (larb1/VDEC off) — bad\n");
	else if (allff)
		printf("    => ALL 0xFFFFFFFF: bus not responding (unmapped) — bad\n");
	else
		printf("    => ALIVE (varied values) — VDEC powered & mappable — good\n");

	munmap((void *)p, MAP_LEN);
	return 0;
}

int main(void)
{
	int fd = open("/dev/Vcodec", O_RDWR);

	if (fd < 0) {
		printf("open /dev/Vcodec failed: %s\n", strerror(errno));
		printf("  -> is mtk-vcodec-shim loaded? check: dmesg | grep vcodec-shim\n");
		return 1;
	}
	printf("opened /dev/Vcodec (fd=%d)\n\n", fd);

	dump(fd, VDEC_SYS_PA, "VDEC_SYS",  8);
	putchar('\n');
	dump(fd, VDEC_BLK_PA, "VDEC_MISC", 16);

	close(fd);
	return 0;
}
