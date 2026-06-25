# MT7623 VPU bring-up — implementation notes & status

Goal: drive the MT7623N (BPI-R2) hardware video decoder by reusing the prebuilt
**armhf MTK VPU userspace** (`libvcodecdrv.so` → `/dev/Vcodec`), backed by a small
mainline-kernel char-device shim. ABI recovery + rationale: `MT7623N_VPU_RESEARCH_BRIEFING.md`.

> **History:** an earlier version of this file described porting the android-mtk-3.18
> `videocodec` BSP driver into the 4.4 BSP. That was abandoned: the real target kernel is
> frank-w's mainline **6.12** (`BPI-Router-Linux`), where the BSP driver can't build
> (`mtk_smi_larb_get` removed, no `drivers/misc/mediatek/`, no VAL/HAL framework). We wrote
> a minimal modern shim instead. The 4.4 reference tree still lives in `videocodec-mt7623/`.

---

## What was built (kernel side) — `drivers/misc/mtk-vcodec-shim/`

Branch `6.12_bpi-r2_vpu` in `vpu-bringup/BPI-Router-Linux`. A ~400-line char driver giving
`/dev/Vcodec` exactly the recovered ABI:

- **mmap**: VDEC register banks `0x16000000` (1 page) + `0x16020000`–`0x16028fff` (noncached,
  `remap_pfn_range`) and driver-allocated DMA-coherent buffers (`dma_mmap_coherent`).
- **ioctls** `_IOW('M', nr)`: real `LOCKHW`/`UNLOCKHW` (mutex), `WAITISR`, `ALLOC/FREE_NON_CACHE_BUFFER`,
  `GET_CORE_NUMBER`=1; the rest no-op success. Numbers vendored byte-identical from the android
  driver (`vcodec_shim_abi.h`).
- **VDEC power**: PM **device-link to `larb1` + `pm_runtime_resume_and_get`** — the 6.12 way
  (`mtk_smi_larb_get` is gone), identical to the lima MT7623 SMI-larb fix. Pulls up
  `MT2701_POWER_DOMAIN_VDEC` + `CLK_VDEC_CKGEN`/`CLK_VDEC_LARB` (from larb1's existing DT props).
- **Decode completion**: **polls** `VDEC_BASE+0xA4` bit16 (`VCODEC_MT7623_POLL_DECODE`, default y).
  The MT7623 VDEC GIC SPI is undocumented (datasheet omits the interrupt table; no upstream DTS
  has it), so polling sidesteps it. Add `interrupts = <GIC_SPI N IRQ_TYPE_LEVEL_LOW>` + flip the
  Kconfig off later if the SPI is ever pinned down.
- DT node `vcodec@16020000` (`mediatek,mt7623-vcodec-shim`, `mediatek,larb=<&larb1>`) in
  `mt7623n.dtsi`; `CONFIG_MTK_VCODEC_SHIM=y` in `mt7623n_evb_fwu_defconfig`.

`vcodec_mmap`'s allow-list already covers the full userspace window, unchanged.

---

## Status (verified on hardware)

- ✅ **Shim works**: `tools/smoke_vcodec.c` — `/dev/Vcodec` opens, both reg banks mmap,
  `VDEC_SYS@0x16000000` reads real values (`0x111` clk-gate, `0x0aa5aaa5` sig); `VDEC_MISC` idle.
  ⇒ larb1/VDEC powered, mmap path correct. (Same mechanism lima proved with kmscube over HDMI.)
- ✅ **Blobs run under a bionic chroot** on the Debian rootfs: `tools/android-chroot.sh`
  (mount `system_raw.ext4` at `$ROOT/system`, bind `/dev,/proc,/sys`, run). No binder/servicemanager
  hang; `omx_ut` executes its gtest suite.
- ❌ **OMX path is a dead end.** `libMtkOmxCore` NEEDs `libbinder`/`libui`; `libMtkOmxVdecEx`
  NEEDs `libion`/`libion_mtk`/`libgralloc_extra`/`libstagefright`/`libhardware`. It allocates
  frames via ION + gralloc — neither exists on mainline. `omx_ut` "Fail to prepare" happens in
  this layer, before touching `/dev/Vcodec` (confirmed by strace: no Vcodec open).
- ✅ **`libvcodecdrv` is the clean path** (no ion/gralloc/stagefright/binder; just `libvcodec_oal`/
  `_utility` + MTK `libbwc`/`libm4u` + codec algos + bionic). Blobs are the **mt7623 build**
  (embedded path `hardware/libvcodec/mt7623/...`) ⇒ chip→register tables already match our silicon.

### Current blocker (the thing task-1 attacks)

`h264_dec_init` fails on `VDEC_DRV_QUERY_TYPE_CHIP_NAME` → `VAL_CHIP_NAME_UNKNOWN`. The H264 HAL
gates **every** register read/write on the chip name, so nothing decodes until it resolves.
Chip name is **not** a property and **not** an obvious file. `eVDecDrvQueryCapability` contains
the `/dev/devmap` eFuse read (720p cap — non-fatal when `/dev/devmap` is absent) plus a separate
`CHIP_NAME` case that's failing. **Hypothesis: chip name is also read via `/dev/devmap`** (a SoC
config/chip-id map) → a `/dev/devmap` shim returning an MT7623/`ROME`/`DENALI` chip-id may unblock.
The `VAL_CHIP_NAME_*` enum has no MT7623; it maps to one of MT6516..MT6795/MT8127/8135/ROME/DENALI.

---

## Remaining work (Plan B — proprietary codec-API RE)

Decode-via-`libvcodecdrv` needs reverse-engineering MTK's `eVDecDrv*` API:
1. **chip-name source** (current task) — find what `CHIP_NAME` reads; provide it (likely `/dev/devmap`).
2. `eVDecDrv*` sequence + buffer-descriptor structs (Rosetta stone: disassemble how
   `libMtkOmxVdecEx` calls them).
3. buffers via `/dev/Vcodec ALLOC_NON_CACHE_BUFFER` (avoids ION); watch `libm4u`/M4U.
This is open-ended RE (days+), unlike the mechanical shim work.

### M4U/IOMMU caveat (phase 2)
The `vcodec` DT node has **no `iommus`** prop ⇒ `dma_alloc_coherent` hands out physical addresses
the VPU reaches directly (M4U bypass). If decode output is corrupt/faults, revisit IOMMU attach.

---

## Build / test recap
- Build: `build.sh` on the `6.12_bpi-r2_vpu` branch (build.sh fixes for out-of-tree
  `modules_install` + `LOCALVERSION` are committed — cherry-pick **both** build.sh commits if
  moving to another branch, or modules hit a vermagic `+` mismatch).
- `lima` (=m) needs `modprobe --force-vermagic lima` until rebuilt with matching `LOCALVERSION`.
- Tools in `tools/`: `smoke_vcodec.c` (register go/no-go), `android-chroot.sh` (setup/shell/run/diag/trace).
