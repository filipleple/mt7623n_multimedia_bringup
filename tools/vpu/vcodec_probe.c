// SPDX-License-Identifier: GPL-2.0
/*
 * vcodec_probe — empirical probe of libvcodecdrv (bionic, run inside the chroot).
 *
 * dlopen()s libvcodecdrv directly (no OMX) and exercises the low-level API with
 * our own printf. Every risky call runs in a forked child so a crash reports
 * cleanly (signal N) instead of taking down the whole probe.
 *
 * Recovered signatures (from disassembly):
 *   int eVDecDrvQueryCapability(uint type, void *in, void *out);  // type 3 = CHIP_NAME
 *   int eVDecDrvCreate(void **outHandle, uint format);            // 0x348-byte instance
 *   int eVDecDrvInit(void *handle, void *cfg1, void *cfg2);       // switches on format
 */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <dlfcn.h>
#include <unistd.h>
#include <sys/wait.h>

static void *H;
typedef int (*qcap_fn)(unsigned int, void *, void *);
typedef int (*create_fn)(void **, unsigned int);

/* run fn() in a child; it prints its own result. parent reports crashes. */
static void isolate(const char *tag, void (*fn)(void))
{
	pid_t p = fork();
	if (p == 0) { fn(); fflush(stdout); _exit(0); }
	int st; waitpid(p, &st, 0);
	if (WIFSIGNALED(st))
		printf("  [%s] CRASHED: signal %d\n", tag, WTERMSIG(st));
}

static unsigned int g_type;
static void do_qcap(void)
{
	qcap_fn q = (qcap_fn)dlsym(H, "eVDecDrvQueryCapability");
	unsigned char in[256] = {0}, out[256] = {0};
	int ret = q(g_type, in, out);
	uint32_t *w = (uint32_t *)out;
	printf("  type %u -> ret=%d (0x%x)  out[0..3]=%08x %08x %08x %08x%s\n",
	       g_type, ret, ret, w[0], w[1], w[2], w[3],
	       g_type == 3 ? "   <= CHIP_NAME" : "");
}

static unsigned int g_fmt;
static void do_create(void)
{
	create_fn c = (create_fn)dlsym(H, "eVDecDrvCreate");
	void *handle = NULL;
	int ret = c(&handle, g_fmt);
	printf("  eVDecDrvCreate(&h, fmt=0x%x) -> ret=%d (0x%x)  handle=%p\n",
	       g_fmt, ret, ret, handle);
}

int main(void)
{
	printf("== dlopen libvcodecdrv.so ==\n");
	H = dlopen("libvcodecdrv.so", RTLD_NOW | RTLD_GLOBAL);
	if (!H) { printf("dlopen FAILED: %s\n", dlerror()); return 1; }
	printf("dlopen OK\n\n== eVDecDrvQueryCapability(type 0..5), fork-isolated ==\n");
	for (g_type = 0; g_type <= 5; g_type++)
		isolate("qcap", do_qcap);

	printf("\n== eVDecDrvCreate with candidate H264 formats, fork-isolated ==\n");
	unsigned int fmts[] = {0x2, 0x20, 0x40, 0x80, 0x2000, 0x4000000};
	for (unsigned i = 0; i < sizeof(fmts)/sizeof(fmts[0]); i++) {
		g_fmt = fmts[i];
		isolate("create", do_create);
	}
	dlclose(H);
	return 0;
}
