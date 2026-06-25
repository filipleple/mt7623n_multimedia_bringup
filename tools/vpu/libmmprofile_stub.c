// SPDX-License-Identifier: GPL-2.0
/*
 * Stub libmmprofile.so for the MT7623 VPU bring-up.
 *
 * libvp9dec_sa.ca7.so (a hard NEEDED of libvcodecdrv) imports three MMProfile
 * symbols, but libmmprofile.so is absent from the BPI-R2 Android 6 system image,
 * so dlopen(libvcodecdrv) fails. MMProfile is MediaTek's performance-profiling
 * facility — purely observational — so no-op stubs satisfy the linker without
 * affecting decode. Real prototypes (irrelevant for no-ops; C ABI ignores extra
 * args, return value in r0):
 *   MMP_Event MMProfileRegisterEvent(MMP_Event parent, const char *name);
 *   void      MMProfileEnableEvent(MMP_Event event, long enable);
 *   MMP_LogResult MMProfileLogMetaStringEx(MMP_Event, type, d1, d2, const char*);
 *
 * Build (bionic, same NDK image):
 *   $CC -shared -o libmmprofile.so libmmprofile_stub.c
 */
unsigned int MMProfileRegisterEvent(unsigned int parent, const char *name)
{
	(void)parent; (void)name;
	return 0;            /* event id 0; subsequent logs are no-ops anyway */
}

void MMProfileEnableEvent(unsigned int event, long enable)
{
	(void)event; (void)enable;
}

int MMProfileLogMetaStringEx(unsigned int event, int type,
			     unsigned int d1, unsigned int d2, const char *str)
{
	(void)event; (void)type; (void)d1; (void)d2; (void)str;
	return 0;
}
