# MT7623N VPU bring-up — consolidated status & roadmap

**Read this first.** Single source of truth for the BPI-R2 (MT7623N) hardware video
decoder bring-up. Links out to the deep docs and the code/tooling.

- Deep ABI/RE findings: `MT7623N_VPU_RESEARCH_BRIEFING.md`
- Kernel shim implementation notes: `PORT_NOTES_videocodec_mt7623.md`
- Tooling: `tools/` (see index at bottom)
- Kernel branch: `BPI-Router-Linux` @ `6.12_bpi-r2_vpu`

---

## TL;DR

Approach: reuse the prebuilt **armhf MTK VPU userspace** (`libvcodecdrv.so`) on a
mainline (6.12) kernel via small shims, instead of porting MTK's BSP or writing a
V4L2 driver from scratch.

Status: the entire path to a decode is mapped and **everything works except one
remaining blocker — MediaTek's M4U (IOMMU) userspace ABI (`/dev/M4U`), which mainline
doesn't provide.** Getting an actual decoded frame requires one more substantial
component: an **M4U shim**. Everything up to that point is proven on hardware.

---

## Architecture

```
prebuilt armhf userspace (Android/bionic)          mainline 6.12 kernel
  libvcodecdrv.so  (codec HAL, /dev/Vcodec)  ───▶   mtk-vcodec-shim  → /dev/Vcodec   ✅ DONE
   ├─ libvcodec_utility.so (HAL/val, M4U)    ───▶   (no M4U driver)  → /dev/M4U      ❌ BLOCKER
   ├─ libvcodec_oal.so     (OS abstraction)
   └─ libvp{8,9}dec_sa…    (codec algos)     ──┐
                                               └─ needs libmmprofile.so (stubbed)    ✅ DONE
run under a bionic chroot on the Debian rootfs (Android libs can't run on glibc)     ✅ DONE
```

The OMX layer (`libMtkOmxVdecEx`/`libMtkOmxCore`) was **ruled out**: it hard-needs
`libion`/`libgralloc_extra`/`libstagefright`/`libbinder` — Android's graphics/media
HAL, impractical on mainline. The clean path is `libvcodecdrv` direct.

---

## What's done & proven on hardware

| # | Result | Evidence |
|---|--------|----------|
| 1 | **`/dev/Vcodec` kernel shim** — mmap of VDEC reg banks (`0x16000000` + `0x16020000`–`28fff`) + DMA buffers; `_IOW('M',…)` ioctls; VDEC power via PM device-link to `larb1` + `pm_runtime_resume_and_get` (same as the lima fix). | `drivers/misc/mtk-vcodec-shim/` on `6.12_bpi-r2_vpu`; `tools/smoke_vcodec.c` passed (regs read live values, larb powered). |
| 2 | **Full `/dev/Vcodec` ABI reverse-engineered** — every ioctl number + the mmap region table. | `MT7623N_VPU_RESEARCH_BRIEFING.md` |
| 3 | **Blobs load & run on mainline** via a bionic chroot (Android `system_raw.ext4` mounted at `$ROOT/system`, `/dev,/proc,/sys` bound). No binder/servicemanager hang. | `tools/android-chroot.sh` |
| 4 | **`dlopen(libvcodecdrv)` succeeds** after stubbing the one missing lib `libmmprofile.so` (3 no-op `MMProfile*` syms; `libvp9dec_sa` hard-needs it, absent from the image). | `tools/libmmprofile_stub.c`; `tools/vcodec_probe.c` → `dlopen OK`, all `eVDecDrv*` resolve. |
| 5 | **Chip-name is NOT a blocker** — `eVDecDrvQueryCapability(type 3=CHIP_NAME)` returns `ret=0`, chip `0xb` (valid; these are the **mt7623 build** of the blobs, so chip→register tables match our silicon). The omx_ut "Cannot get decoder property" was an OMX-layer red herring. | `vcodec_probe` output |

Recovered API signatures (from disassembly):
`eVDecDrvCreate(void **outHandle, uint format)`,
`eVDecDrvInit(handle, cfg1, cfg2)`,
`eVDecDrvQueryCapability(uint type, void *in, void *out)` (6 types, 0–5).

---

## The remaining blocker — M4U / IOMMU

`eVDecDrvCreate` fails (`ret=1`, `handle=NULL`) for **every** format. Cause (from RE of
`eVideoMemAlloc` in `libvcodec_utility`, the first allocation of the 0x348 instance):

```
eVideoMemAlloc():  VcodecM4u_Init → malloc/memalign → VcodecM4u_Start → (fail) free/Release
VcodecM4u_*  →  libm4u.so (MTKM4UDrv)  →  open(/dev/M4U) + ioctl(MTK_M4U_T_ALLOC_MVA, …)
```

`libm4u` is MediaTek's **M4U (Multimedia Memory Management Unit / IOMMU)** userspace
client. It opens a `/dev/M4U` char device and uses the `MTK_M4U_T_*` ioctl family
(`ALLOC_MVA`, `DEALLOC_MVA`, `CONFIG_PORT`, `CACHE_SYNC`, `CACHE_FLUSH_ALL`,
`INSERT_TLB_RANGE`, `DUMP_*`) to map buffers and hand back an **MVA** (M4U virtual
address) the VPU masters with. **Mainline 6.12 has no `/dev/M4U`** — it uses the generic
IOMMU framework (`MTK_IOMMU_V1`), not MTK's legacy ioctl ABI. So `VcodecM4u_Start` fails
→ `eVideoMemAlloc` fails → `Create` fails.

Key subtlety: `eVideoMemAlloc` `malloc`s a **scattered (non-contiguous)** buffer and asks
M4U to map it. So a trivial "return physical = MVA" stub will **not** yield a real decode
(the VPU can't reach scattered pages). A correct fix must produce a real device-side
mapping.

### Two ways to bridge it (the M4U shim sub-project)

1. **Kernel `/dev/M4U` shim bridged to mainline IOMMU** (the real fix). A char driver
   exposing the `MTK_M4U_T_*` ioctl ABI; `ALLOC_MVA` pins the userspace pages
   (`get_user_pages`), attaches/maps them into the vdec larb's IOMMU domain via the
   mainline `iommu_*` API (or `MTK_IOMMU_V1`), and returns the resulting IOVA as the MVA;
   `CONFIG_PORT` enables the right larb port; `CACHE_SYNC` does dma cache maintenance.
   Comparable in scope to the Vcodec shim, plus real IOMMU integration.
2. **Force physically-contiguous allocation + bypass.** Make the buffers CMA/`dma_alloc_coherent`
   (phys-contig) and run the vdec larb untranslated, returning physical as MVA. Cleaner
   addressing but doesn't match the blob's `malloc`+map pattern without intercepting
   allocation — likely needs an `libm4u`/`eVideoMemAlloc` userspace shim too.

Reference: the `MTK_M4U_T_*` ioctl struct ABI can be recovered from `libm4u.so`
(disassembly) and/or the android-mtk-3.18 `m4u` kernel driver
(`drivers/misc/mediatek/m4u/`), the same source the Vcodec ABI came from.

---

## Roadmap to a decoded frame

1. **Confirm the `/dev/M4U` node name** — `tools/android-chroot.sh straceprobe` (look for the
   failing `open`). Needed to create the node.
2. **RE the `MTK_M4U_T_ALLOC_MVA`/`CONFIG_PORT`/`CACHE_SYNC` ioctl structs** from `libm4u.so`
   (+ cross-ref android-mtk-3.18 `m4u` driver).
3. **Write the M4U shim** (option 1): `/dev/M4U` char device → mainline IOMMU mapping for the
   vdec larb. Verify incrementally with `vcodec_probe` (Create should return 0 + a handle).
4. **Drive `eVDecDrvInit` → `Decode`** in `vcodec_probe`: allocate bitstream/frame buffers,
   feed a raw Annex-B H.264 frame, dump the output YUV. (Init's `cfg1/cfg2` structs are the
   next RE step once Create succeeds.)
5. Validate output (`ffplay -f rawvideo -pix_fmt nv12 …`).

Then, optionally, productionize: a cleaner runtime than the chroot, and decide whether to
keep the blob path or invest in a from-scratch V4L2 stateless driver using the register
knowledge.

---

## Artifacts index

**Kernel (`BPI-Router-Linux`, branch `6.12_bpi-r2_vpu`):**
- `drivers/misc/mtk-vcodec-shim/{vcodec_shim.c,vcodec_shim_abi.h,Kconfig,Makefile,README.md}` — the `/dev/Vcodec` shim.
- `arch/arm/boot/dts/mediatek/mt7623n.dtsi` — `vcodec@16020000` node.
- `arch/arm/configs/mt7623n_evb_fwu_defconfig` — `CONFIG_MTK_VCODEC_SHIM=y`.
- Commits: shim, defconfig, and **two** `build.sh` fixes (out-of-tree `modules_install`,
  `LOCALVERSION` vermagic). Cherry-pick **both** build.sh commits with the shim.
- Depends on the lima `drm/lima: power the MediaTek SMI larb on MT7623` commit (proves the
  larb-power mechanism the shim reuses).

**Tooling (`tools/`):**
- `smoke_vcodec.c` — register-level go/no-go (glibc, native build on the board).
- `android-chroot.sh` — `setup|shell|run|diag|trace|probe|straceprobe|teardown`.
- `vcodec_probe.c` — bionic harness: dlopen libvcodecdrv, exercise the API (fork-isolated).
- `libmmprofile_stub.c` — no-op stub for the missing `libmmprofile.so`.
- `Dockerfile.ndk` — NDK cross-compiler image (armv7/API23) for the bionic probes.

**Reference:**
- `MT7623N_VPU_RESEARCH_BRIEFING.md` — full ABI recovery, register map, ioctl numbers.
- `PORT_NOTES_videocodec_mt7623.md` — shim implementation detail.
- `vpu-artifacts/` — the extracted blobs + `analysis/` (capstone scripts, disasm).
- `2017-0210-bpi-r2-android6/system_raw.ext4` — Android 6 system image (the blobs + bionic).

---

## One-paragraph summary for a fresh reader

We can drive the MT7623 VPU's userspace blobs on a mainline 6.12 kernel: a small
`/dev/Vcodec` shim (register mmap + larb power, proven on HW) plus a bionic chroot get
`libvcodecdrv` loaded and its API resolving, and the H264 decoder's chip detection works.
The single remaining gap is MediaTek's **M4U IOMMU**: the decoder allocates buffers through
`libm4u` → `/dev/M4U` (the `MTK_M4U_T_*` ioctl ABI), which mainline doesn't expose, so
`eVDecDrvCreate` fails at its first allocation. Finishing the job means writing an **M4U
shim** that bridges those ioctls to the mainline IOMMU — a self-contained next sub-project,
with the ABI recoverable the same way the (working) Vcodec ABI was.
