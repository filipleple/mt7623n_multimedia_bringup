# MT7623N VPU Bringup — Research Briefing

> Feed this document to Claude Code CLI as context before continuing research or development.
> **Working directory (this VM, constrained local mount):** `/root/workspace/vpu-bringup/`
> - BSP kernel clone: `/root/workspace/vpu-bringup/bpi-r2-bsp-4.4/`
> - Extracted userspace/boot artifacts: `/root/workspace/vpu-bringup/vpu-artifacts/`
> - Analysis scripts + dumps: `/root/workspace/vpu-bringup/vpu-artifacts/analysis/`
> (Original briefing referenced `~/workspace/offtop/mali-gpu-bringup/` — paths in the
> command blocks below are historical; substitute the paths above.)

---

## ⚡ UPDATE 2026-06-25 — Steps 2 & 3 Results (READ FIRST)

Two earlier assumptions in this briefing were **wrong**. Corrected findings:

### Correction 1 — the BSP does NOT contain the BSP-style drivers (Step 2)

The `BPI-R2-bsp` kernel is **`linux-mt`, version 4.4.70** (the tree `build.sh`
builds; `linux-kernel/` is an unrelated Android goldfish/emulator tree). Exhaustive search:

- ❌ No `drivers/misc/mediatek/devmap/` — does not exist (only unrelated `s390/.../dasd_devmap.c`).
- ❌ No `drivers/misc/mediatek/videocodec/` — does not exist.
- ⚠️ The only vcodec driver present is the **mainline V4L2 `drivers/media/platform/mtk-vcodec/`**,
  which is the **wrong architecture**: compatible strings are `mt8173-vcodec-*` and
  `mt2712-vcodec-*` only (no mt7623/mt2701), and it is **firmware/IPI-based**
  (`vdec_vpu_if.c`, `venc_vpu_if.c` → `request_firmware`). It is **not enabled** in
  `mt7623n_evb_bpi_defconfig`.
- ✅ DTS scaffolding present but inert: `mt7623.dtsi` has `vdecsys: syscon@16000000`
  (`mediatek,mt7623-vdecsys`/`mt2701-vdecsys`, reg `0x16000000 0x1000`) and
  `larb1: larb@16010000`. `CONFIG_MTK_SMI=y`, `CONFIG_MTK_SCPSYS=y`, `CONFIG_MTK_IOMMU_V1=y`.
  **No consumer device node drives them.**

→ The Android VPU stack lived in the **Android 3.10 kernel**, which is NOT in this repo.
The "drivers already in BPI-R2-bsp" hope is dead. Viable paths = port the MTK
`videocodec` driver (creates `/dev/Vcodec`), or write a thin char driver satisfying the
ABI below.

### Correction 2 — the real device is `/dev/Vcodec`, NOT `/dev/devmap` (Step 3)

Disassembly (capstone, Thumb-2) of the userspace libs revealed the layering:

```
libMtkOmxVdecEx.so  →  libvcodecdrv.so  →  libvcodec_utility.so  →  /dev/Vcodec  (register mmap + HW lock/ISR ioctls)
                                        ↘  libvcodec_oal.so      →  buffer mgmt / M4U / ashmem
```

- **`/dev/devmap`** is used by `libvcodecdrv.so` for **eFuse reads only** — a single ioctl
  `_IOR('d', 1, __u32)` = **`0x80046401`**, called twice (decoder + encoder eFuse SKU probe;
  bit 4 of the returned word = "limit to 720p"). Log strings: `"eFuse read fail, limit to 720p"`,
  `"venc eFuse read fail, limit to 720P"`. **Not the register path.** Low priority / can be stubbed.

- **`/dev/Vcodec`** (opened in `libvcodec_utility.so`) **is the actual VPU driver**: it mmaps
  the HW register banks into userspace and exposes HW-lock/ISR/power ioctls. This is the
  **real porting target** and matches the MTK `videocodec` char driver.

#### `/dev/Vcodec` mmap ABI (register banks)

`eHalGetMMAP` issues, per region: `mmap(NULL, len, PROT_READ|PROT_WRITE, MAP_SHARED, fd, phys_base)`
— **the 6th arg (offset) is the raw physical address** (kernel sees `vm_pgoff = phys>>12`).
prot=`3`, flags=`1` (MAP_SHARED). 13 mappings over the vdecsys window:

| phys base    | len     | notes (region names from `.so` strings) |
|--------------|---------|------------------------------------------|
| `0x16000000` | `0x100` | VDEC_SYS (vdecsys top / clock gating)    |
| `0x16020000` | `0x200` | VDEC_MISC                                |
| `0x16021000` | `0x400` | VDEC_VLD                                 |
| `0x16021000` | `0x1000`| VDEC_VLD_TOP (window over VLD)           |
| `0x16022000` | `0x1000`| VDEC_MC                                  |
| `0x16023000` | `0x1000`| VDEC_PP                                  |
| `0x16024000` | `0x300` | VDEC_AVC_VLD                             |
| `0x16024000` | `0x1000`| VDEC_AVC_MV (window over AVC)            |
| `0x16025000` | `0x1000`| VDEC_HEVC_VLD                            |
| `0x16026000` | `0x1000`| VDEC_HEVC_MV                             |
| `0x16027000` | `0x1000`| VDEC_VP8_VLD / VP6_VLD                    |
| `0x16028000` | `0x1000`| VDEC_VP8_VLD2                            |

Region name list (from `libvcodec_utility.so` strings): `VDEC_SYS, VDEC_MISC, VDEC_VLD,
VDEC_VLD_TOP, VDEC_MC, VDEC_PP, VDEC_AVC_VLD, VDEC_AVC_MV, VDEC_HEVC_VLD, VDEC_HEVC_MV,
VDEC_VP6_VLD, VDEC_VP8_VLD, VDEC_VP8_VLD2`. **Driver must permit mmap of phys pages
`0x16000000` (1 page) and `0x16020000`–`0x16028fff`.** There is also a `VENC_HW_BASE`
region (encoder) and an M4U/ashmem path for DMA buffers (`libvcodec_oal.so`).

#### `/dev/Vcodec` ioctl ABI

All ioctls: magic **`'M'` (0x4d)**, direction **`_IOW`**, arg size **4 bytes** (`_IOW('M', nr, __u32)`).
Observed `nr` values (raw request → decoded):

| request      | nr  | request      | nr  | request      | nr  |
|--------------|-----|--------------|-----|--------------|-----|
| `0x40044d0b` | 11  | `0x40044d20` | 32  | `0x40044d29` | 41  |
| `0x40044d0d` | 13  | `0x40044d21` | 33  | `0x40044d30` | 48  |
| `0x40044d15` | 21  | `0x40044d22` | 34  | `0x40044d31` | 49  |
| `0x40044d16` | 22  | `0x40044d23` | 35  | `0x40044d32` | 50  |
| `0x40044d17` | 23  | `0x40044d24` | 36  | `0x40044d33` | 51  |
| `0x40044d18` | 24  | `0x40044d28` | 40  | `0x40044d34` | 52  |

These map onto the MTK `videocodec` driver's `VCODEC_*` ioctl family (SET_THREAD_ID,
LOCKHW/UNLOCKHW, WAITISR, INC/DEC_PWR, alloc/free non-cache buffer, MCI/EMI/DVFS ctrl,
etc.) — cross-reference exact `nr→name` against the android-mtk `videocodec` headers.

#### Revised PoC path (hacky-OK — reuse the prebuilt blobs)

The userspace blobs are armhf and run as-is. We do **not** need to rewrite them. We need a
kernel char device `/dev/Vcodec` that:
1. Allows `mmap` of the physical register pages listed above (a `remap_pfn_range` on
   `vm_pgoff`, range-checked to the vdecsys window — essentially the BSP `videocodec`
   mmap handler).
2. Implements the `_IOW('M', …)` ioctls — at minimum LOCKHW/UNLOCKHW/WAITISR (HW mutex +
   IRQ wait on the vdec interrupt) and the power/clock enable for vdecsys+larb1.
3. Optionally a `/dev/devmap` returning a sane eFuse word (stub: return 0 → no 720p limit).

The MTK `videocodec` driver from `android-mtk-3.18` is the closest match (it creates
`/dev/Vcodec` with magic `'M'`). Port it for mt2701/mt7623 register bases (above) + wire the
mainline `vdecsys`/`larb1` clocks/power, rather than writing from scratch.

Analysis tooling used: `vpu-artifacts/analysis/abi_scan2.py` (call-site finder),
`decode.py` (ioctl `_IOC` decoder). System `objdump` lacks ARM; capstone+pyelftools via pip.

---

## ⚡ UPDATE 2026-06-25 — Step 4: cross-referenced android-mtk-3.18 `videocodec` (THE driver)

Fetched `drivers/misc/mediatek/videocodec/` from `android-mtk-3.18` (gitiles `?format=TEXT`).
The ioctl defs live in `mt8173/videocodec_kernel_driver.h`; driver in
`mt8173/videocodec_kernel_driver.c`. **Every recovered ioctl maps 1:1 to a `VCODEC_*` name**
(magic `MFV_IOC_MAGIC = 'M'`, arg `unsigned int`). The userspace blobs are built against
*exactly this driver's ABI*:

| nr | name | nr | name |
|----|------|----|------|
| 0x0b | `VCODEC_WAITISR` | 0x23 | `VCODEC_FREE_NON_CACHE_BUFFER` |
| 0x0d | `VCODEC_LOCKHW` | 0x24 | `VCODEC_SET_THREAD_ID` |
| 0x15 | `VCODEC_INC_ENC_EMI_USER` | 0x28 | `VCODEC_DEC_PWR_USER` |
| 0x16 | `VCODEC_DEC_ENC_EMI_USER` | 0x29 | `VCODEC_GET_CPU_LOADING_INFO` |
| 0x17 | `VCODEC_INC_DEC_EMI_USER` | 0x30 | `VCODEC_GET_CORE_LOADING` |
| 0x18 | `VCODEC_DEC_DEC_EMI_USER` | 0x31 | `VCODEC_GET_CORE_NUMBER` |
| 0x20 | `VCODEC_INITHWLOCK` | 0x32 | `VCODEC_SET_CPU_OPP_LIMIT` |
| 0x21 | `VCODEC_DEINITHWLOCK` | 0x33 | `VCODEC_UNLOCKHW` |
| 0x22 | `VCODEC_ALLOC_NON_CACHE_BUFFER` | 0x34 | `VCODEC_MB` |

### Why this is a small port (decode-only PoC)

The driver is **mostly SoC-agnostic** — it pulls addresses + IRQ from device tree, and its
mmap allow-list already covers the MT7623 window:

- **mmap handler (`vcodec_mmap`):** plain `remap_pfn_range(vma, vm_start, vm_pgoff, len, noncached)`
  range-checked against `VDEC_BASE_PHY=0x16000000, VDEC_REGION=0x29000` → covers
  `0x16000000`–`0x16029000`, which **fully contains our recovered map window** (`0x16000000`–`0x16028fff`).
  The VDEC base is **identical on mt8173 and mt2701/mt7623**. → **mmap path needs ZERO changes.**
  (Also handles userspace mmap of driver-allocated DMA buffers via `grNonCacheMemoryList`, so
  `ALLOC_NON_CACHE_BUFFER` gives contiguous buffers without a separate ION/M4U path.)
- **Addresses/IRQ from DT** (`vcodec_probe` binds `of_match` = `"mediatek,mt8173-vdec_gcon"`):
  - `mediatek,mt8173-vdec_gcon` → vdecsys @ `0x16000000` (`KVA_VDEC_GCON_BASE`)
  - `mediatek,mt8173-vdec` → vdec codec block @ `0x16020000` + vdec IRQ (`of_iomap`/`irq_of_parse_and_map`)
  - ISR reads `KVA_VDEC_BASE+0xA4` (decode-done) / `KVA_VDEC_MISC_BASE` — same offsets on mt7623.
- **`vcodec_probe` does NOT `BUG_ON`** — all `devm_clk_get`+`BUG_ON` are `#if 0`/commented. Probe
  just `register_chrdev_region` + `cdev_add` + `class_create` + `device_create("Vcodec")` + `request_irq`.
- **Power/clock (CONFIG_OF path):** `vdec_power_on()` = `mtk_smi_larb_clock_on(1, true)` —
  i.e. power **SMI larb1** (the vdec arbiter) + vdec clocks. ⚠️ This is the **same SMI-larb-power
  gotcha** as [[project_bpir2_lima_mali]] (lima needed its display-domain larb forced on). The BSP
  `mtk_smi_larb_clock_on()` API isn't in mainline 4.4.70 (`CONFIG_MTK_SMI=y` = mainline `mtk-smi`).

### Concrete port checklist (hacky, decode PoC)

1. **Take** `mt8173/videocodec_kernel_driver.c` + `.h` (+ `include/`) into the BSP at
   `drivers/misc/mediatek/videocodec/`. Add Kconfig+Makefile, enable in `mt7623n_evb_bpi_defconfig`.
2. **DT:** add two nodes to `mt7623.dtsi` — reuse the mt8173 compatible strings (hacky, no code
   change) pointing at mt7623 addresses:
   - `vdec_gcon`: `compatible="mediatek,mt8173-vdec_gcon"`, `reg=<0 0x16000000 0 0x1000>`
   - `vdec`: `compatible="mediatek,mt8173-vdec"`, `reg=<0 0x16020000 0 0x9000>`, `interrupts=<vdec irq>`
   (Find the MT7623 vdec IRQ number — TODO, check mt7623.dtsi/mt2701 docs.)
3. **Power/clock:** replace `mtk_smi_larb_clock_on(1,true)` with one of:
   - (proper) enable mainline mt2701 vdec clocks (`clk-mt2701-vdec`: `CLK_VDEC_CKGEN`,
     `CLK_VDEC_LARB`) + larb1 + scpsys `MT2701_POWER_DOMAIN_VDEC` via the clk/genpd framework;
   - (hackiest) force the vdec power domain + larb1 clocks ON at boot (genpd/clk shim, mirroring
     the lima workaround) and make `vdec_power_on/off` refcount-only.
4. **Strip/disable venc** paths (skip for decode PoC; venc node lookups would return NULL).
5. **`/dev/devmap` eFuse:** optional stub returning `0` (no 720p cap). Probably non-fatal if absent.
6. **Run:** prebuilt `libvcodecdrv.so`+`libvcodec_utility.so`+`libMtkOmxVdecEx.so` (armhf) + `omx_ut`.

Driver fetched to scratchpad (`vkd.c`, `vkd.h`); re-fetch from
`android.googlesource.com/kernel/mediatek/+/android-mtk-3.18/drivers/misc/mediatek/videocodec/`.

**→ Concrete port (DT nodes + power/clock patch + Kbuild + risks): see
`PORT_NOTES_videocodec_mt7623.md`.** Key resolved facts: power/clock = swap
`mtk_smi_larb_clock_on(1,true)` → `mtk_smi_larb_get(larb1.dev)` (this kernel exports it;
powers `MT2701_POWER_DOMAIN_VDEC` + `CLK_VDEC_CKGEN`/`CLK_VDEC_LARB` — same SMI-larb-power
crux as the lima effort). Open item: **vdec GIC SPI number is unverified** (mt8173=204,
mt2712=212, MT2701/MT7623 has no public DTS value — confirm via datasheet or `/proc/interrupts`,
poll-fallback available).

---

## Hardware

- **Board:** BananaPi BPI-R2
- **SoC:** MediaTek MT7623N (quad-core Cortex-A7 @ 1.3GHz)
- **GPU:** Mali-450 MP4 (Utgard architecture) — Lima driver, **currently being debugged** (separate effort)
- **VPU:** Multi-standard video accelerator — H.264, H.265, MPEG-2, VC-1, VP8/9, MPEG-4, MJPEG — **this is the subject of this document**
- **WiFi/BT:** MT6625L companion chip (SDIO/UART), onboard, **not** in the SoC itself
- **Ethernet:** MT7530 switch (5x GbE), separate from MT7623N
- **RAM:** 2GB DDR3
- **eMMC:** 8GB

---

## VPU Architecture — Key Findings

### No firmware blob

Unlike the MT8173/MT8183 mainline `mtk-vcodec` driver (which loads `vpu.bin` via `request_firmware()`), **the MT7623N VPU does not use a separate firmware blob**. Confirmed by exhaustive inspection of the Android 6.0 BSP image.

The VPU is driven entirely by **direct register programming from userspace** through a kernel char device called `/dev/devmap`. `libvcodecdrv.so` contains the complete hardware sequencing logic for all codecs.

### Stack architecture (Android BSP, working)

```
Android MediaCodec / StageFright
        ↓
libMtkOmxVdecEx.so      (OMX IL component, MtkOmxVdec class)
        ↓
libvcodecdrv.so         (codec HAL: Vdec_Drv_H264_*, Vdec_Drv_H265_*, etc.)
        ↓
/dev/devmap             (kernel char device — ioremaps HW register blocks into userspace)
        ↓
VPU hardware registers  (vdecsys @ 0x16000000)
```

Supporting libs also present in system partition:
- `libvcodec_oal.so` — OS abstraction layer
- `libvcodec_utility.so` — utility layer
- `libMtkOmxCore.so` — OMX core
- `libMtkOmxVenc.so` — encoder OMX component
- `omx_ut` — OMX unit test binary (in `/system/bin/`)
- `mtk_omx_core.cfg` — OMX component registry

### Codec support (confirmed from libMtkOmxVdecEx.so symbols)

H.263, H.264 (+ secure variants), H.265/HEVC (+ secure), MPEG-2, MPEG-4, VC-1/WMV, VP8, VP9, DivX, DivX3, Xvid, S263, MJPEG

### Key symbol names in libvcodecdrv.so

```
eVDecDrvCreate / eVDecDrvInit / eVDecDrvDecode / eVDecDrvDecodeEx
eVDecDrvGetParam / eVDecDrvSetParam / eVDecDrvDeInit / eVDecDrvRelease
eVDecDrvQueryCapability
Vdec_Drv_H264_init / _open / _decode / _destroy / _getSeqInfo
Vdec_Drv_H265_init / _open / _decode / _destroy / _getDisplay / _getFree
H265_HAL_InitVDecHW / bH265_HAL_IsVDecComplete / bH265_VDecIsVLDFetchOk
WMVDecode_HW
```

Only device node opened: `/dev/devmap` — **SUPERSEDED, see UPDATE 2026-06-25 at top.**
`libvcodecdrv.so` uses `/dev/devmap` only for an eFuse probe; the real register device is
`/dev/Vcodec`, opened in `libvcodec_utility.so`.

---

## Linux Kernel Status

### What IS upstream (mainline)

- `drivers/clk/mediatek/clk-mt2701-vdec.c` — clock gating for vdecsys, **mainline**
- DTS compatible: `"mediatek,mt7623-vdecsys"`, `"mediatek,mt2701-vdecsys"` — **mainline**
- `MT2701_POWER_DOMAIN_VDEC` — power domain, **mainline**
- SMI larb1 (vdecsys arbiter) — clock infrastructure, **mainline**

### What is NOT upstream

- `devmap` kernel driver — **does not exist in mainline**
- `videocodec` kernel driver for MT7623/MT2701 — **does not exist in mainline**
- Any V4L2 M2M driver for MT7623 VPU — **does not exist**
- VPU DTS node in mainline mt7623.dtsi — **absent**

### BSP kernel (4.4.70, BPI-R2-bsp)

DTS has `vdecsys` syscon and `larb1` wired up for clock/power scaffolding, but **no vcodec device node instantiated**. The `devmap` and `videocodec` drivers are expected to be in:

```
linux-mt/drivers/misc/mediatek/devmap/
linux-mt/drivers/misc/mediatek/videocodec/
```

**These have not yet been confirmed present** — that is the immediate next step.

### Android kernel (3.10 BSP, not publicly available as source)

This is where the VPU was working. The kernel driver is expected to follow the pattern from `android.googlesource.com/kernel/mediatek android-mtk-3.18` branch:
- `drivers/misc/mediatek/devmap/` — register-map exposure driver
- `drivers/misc/mediatek/videocodec/` — vcodec platform driver

The `android-mtk-3.18` tree has `drivers/misc/mediatek/videocodec/` confirmed present (MT8173 variant). MT7623 variant differs in compatible strings and register offsets.

---

## Confirmed Artifacts

### Android 6.0 image (local)

```
~/workspace/offtop/mali-gpu-bringup/2017-0210-bpi-r2-android6/
├── MT7623_Android_scatter_emmc.txt   # partition map
├── system.img                         # ext4 sparse → converted to system_raw.ext4
├── system_raw.ext4                    # mounted at /tmp/android-system
├── boot.img                           # contains BSP zImage + initrd
├── preloader.bin
├── lk.bin
├── recovery.img
├── secro.img
├── cache.img
├── userdata.img
├── logo.bin
├── tz.img
└── MBR
```

**Key files extracted from system partition** (at `/tmp/android-system` when mounted):

| File | Purpose |
|---|---|
| `/system/lib/libvcodecdrv.so` | **Primary target** — full register-level VPU driver, 524KB |
| `/system/lib/libMtkOmxVdecEx.so` | OMX decoder component |
| `/system/lib/libMtkOmxVenc.so` | OMX encoder component |
| `/system/lib/libMtkOmxCore.so` | OMX core |
| `/system/lib/libvcodec_oal.so` | OS abstraction |
| `/system/lib/libvcodec_utility.so` | Utility layer |
| `/system/etc/mtk_omx_core.cfg` | OMX component registry |
| `/system/bin/omx_ut` | OMX unit test binary |

**Boot image extracted** (at `/tmp/boot-extract/`):
- `zImage` — BSP kernel 3.10 with MT7623 support
- `initrd.img` — ramdisk
- `bootimg.cfg`

Confirmed from `strings zImage`:
- `mediatek,mt7623-vdecsys` and `mediatek,mt2701-vdecsys` DTS strings present in kernel

**No VPU firmware blob exists** — architecture does not require one.

---

## BSP Source Tree (not yet cloned)

```
https://github.com/BPI-SINOVOIP/BPI-R2-bsp   (kernel 4.4.70)
  └── linux-mt/                               ← kernel source
       ├── arch/arm/boot/dts/mt7623.dtsi
       ├── arch/arm/boot/dts/mt7623n-bpi-r2.dts
       └── drivers/misc/mediatek/             ← devmap + videocodec expected here
```

---

## Immediate Next Steps

### 1. Back up key binaries (run these now)

```bash
mkdir -p ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts

# mount system if not already mounted
sudo mount -o loop,ro \
  ~/workspace/offtop/mali-gpu-bringup/2017-0210-bpi-r2-android6/system_raw.ext4 \
  /tmp/android-system

# copy all VPU-relevant userspace artifacts
cp /tmp/android-system/lib/libvcodecdrv.so \
   /tmp/android-system/lib/libvcodec_oal.so \
   /tmp/android-system/lib/libvcodec_utility.so \
   /tmp/android-system/lib/libMtkOmxVdecEx.so \
   /tmp/android-system/lib/libMtkOmxVenc.so \
   /tmp/android-system/lib/libMtkOmxCore.so \
   /tmp/android-system/lib/libstagefright_omx.so \
   ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/

cp /tmp/android-system/etc/mtk_omx_core.cfg \
   ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/

cp /tmp/android-system/bin/omx_ut \
   ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/

# copy boot image artifacts
cp /tmp/boot-extract/zImage \
   /tmp/boot-extract/initrd.img \
   /tmp/boot-extract/bootimg.cfg \
   ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/

# record checksums
sha256sum ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/* \
  > ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/SHA256SUMS

echo "Done. Contents:"
ls -lh ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/
```

### 2. Clone BSP kernel and find devmap + videocodec drivers

```bash
cd ~/workspace/offtop/mali-gpu-bringup/

git clone --depth=1 \
  https://github.com/BPI-SINOVOIP/BPI-R2-bsp.git \
  bpi-r2-bsp-4.4

cd bpi-r2-bsp-4.4

# --- find devmap driver ---
find linux-mt/drivers -iname "*devmap*" 2>/dev/null
grep -r "devmap" linux-mt/drivers/ --include="*.c" --include="*.h" -l 2>/dev/null
grep -r '"devmap"' linux-mt/ -r -l 2>/dev/null

# --- find videocodec driver ---
find linux-mt/drivers -iname "*vcodec*" -o -iname "*videocodec*" 2>/dev/null
grep -r "videocodec\|VCODEC\|vdec_drv\|VDEC" linux-mt/drivers/ \
  --include="*.c" --include="*.h" -l 2>/dev/null

# --- check defconfig for enabled symbols ---
grep -iE "vcodec|vdec|devmap|video_codec|DEVMAP" \
  linux-mt/arch/arm/configs/*mt7623* 2>/dev/null

# --- check full MTK misc driver tree ---
ls linux-mt/drivers/misc/mediatek/ 2>/dev/null

# --- find devmap ioctl definitions (most useful for RE) ---
grep -r "DEVMAP_IOC\|devmap_ioctl\|devmap_open" linux-mt/ -r \
  --include="*.h" --include="*.c" 2>/dev/null | head -40
```

### 3. Inspect devmap ioctl ABI from userspace side

```bash
# what ioctls does libvcodecdrv.so issue against /dev/devmap?
objdump -d ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/libvcodecdrv.so \
  | grep -A2 "ioctl"

# full strings dump for further analysis
strings ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/libvcodecdrv.so \
  > ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/libvcodecdrv_strings.txt

# check ELF imports (what kernel interfaces it depends on besides devmap)
readelf -d ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/libvcodecdrv.so \
  | grep NEEDED

# check all external symbols (unresolved = kernel/other-lib dependencies)
readelf -s ~/workspace/offtop/mali-gpu-bringup/vpu-artifacts/libvcodecdrv.so \
  | grep UND
```

### 4. Check googlesource android-mtk-3.18 for devmap source (reference)

The MT8173 variant of these drivers is publicly available at:
```
https://android.googlesource.com/kernel/mediatek/+/android-mtk-3.18/drivers/misc/mediatek/devmap/
https://android.googlesource.com/kernel/mediatek/+/android-mtk-3.18/drivers/misc/mediatek/videocodec/
```

These are the closest public reference implementations. The MT7623 devmap driver
should be structurally identical; the videocodec driver will differ in register
offsets and the chip-name dispatch table.

---

## Portability Assessment

| Component | Effort | Notes |
|---|---|---|
| `devmap` kernel driver | **Low** | Thin ioremap char device. May already be in BPI-R2-bsp. If not, port from android-mtk-3.18 is straightforward. |
| `videocodec` kernel driver | **Medium** | MTK BSP driver, needs MT7623 register offsets. Reference: android-mtk-3.18 MT8173 variant. |
| DTS vdecsys node | **Done** | Already mainline. |
| DTS vcodec device node | **Low** | Add node pointing at correct register base + clocks once driver exists. |
| Userspace (`libvcodecdrv.so`) | **None needed** | Already compiled for armhf, runs directly if `/dev/devmap` ABI is satisfied. |
| V4L2 M2M wrapper (optional) | **High** | Would be needed for proper mainline integration; not needed for initial PoC. |

**PoC path (least effort):** Port/enable `devmap` driver in frank-w's mainline tree → expose `/dev/devmap` with correct register regions → run `libvcodecdrv.so` + `libMtkOmxVdecEx.so` directly → test with `omx_ut`.

**Proper mainline path:** Write a V4L2 M2M stateless driver using the register knowledge extracted from `libvcodecdrv.so` RE. Much more work, but the right long-term approach.

---

## Related Ongoing Work

- **Lima GPU bringup** on the same board is a separate parallel effort (gpmmu EIO debug).
- frank-w's mainline tree: `https://github.com/frank-w/BPI-Router-Linux`
- MT7623 is essentially MT2701 with extra Ethernet MACs. MT2701 BSP drivers apply directly.
- MT8173 mainline vcodec (mtk-vcodec) uses a *different* architecture (firmware-based IPI),
  not directly applicable here.
