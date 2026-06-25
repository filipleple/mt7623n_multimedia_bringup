# Mali-450 GPU bring-up on BananaPi R2 (MT7623N) — investigation notes

_Last updated: 2026-06-24. Authoritative dump of everything established so far._

## *** SOLVED (2026-06-24) — ROOT CAUSE + FIX ***

**Root cause:** the MT7623 Mali-450 reaches the system bus through the **SMI larb**, which lives
in the **disp/MM power domain**. `mali-utgard` (4.4) declares `larb=<&larb0>` and calls
`mtk_smi_larb_get()` to power+clock it. **Mainline lima's gpu node has NO `larb`, and lima never
powers the SMI** → with the disp/SMI domain off, the entire GPU register block is unreachable →
every register reads 0 → `mmu gpmmu dte write test fail` (-EIO). All the other things
(MFG power domain, mfg_sel/g3d_core clocks, g3dsys reset, regulator) are correct and irrelevant
to the failure.

**PROOF (live, 6.1, no rebuild):** forcing the SMI infra to stay powered —
```
echo on > /sys/bus/platform/devices/1000c000.smi/power/control
echo on > /sys/bus/platform/devices/14010000.larb/power/control   # disp-domain SMI larb
```
then `modprobe lima` → lima probes successfully: `gp/pp0-3/l2` detected, `[drm] Initialized lima`,
`/dev/dri/card0` + `renderD128` appear. The disp domain goes `on`, MFG comes up, dte passes.

**Immediate workaround** (keeps lima working): a oneshot that powers SMI-common + the larb before
loading lima:
```
echo on > /sys/bus/platform/devices/1000c000.smi/power/control
echo on > /sys/bus/platform/devices/14010000.larb/power/control
modprobe lima
```
(Put in a systemd service / init script ordered before lima. Or mark those devices' power/control
`on` at boot.)

**Proper kernel fix (upstreamable):** make lima power the GPU's SMI larb on MT7623 — i.e. add
`larb = <&larb0>` (the disp-domain SMI larb, 14010000) to the gpu node and have lima
`mtk_smi_larb_get()`/device-link it (as mtk-drm/mtk-vcodec do), OR add a genpd device-link / list
the disp/MM domain so runtime PM keeps the SMI powered while the GPU is active. lima upstream lacks
SMI-larb handling for Utgard-on-MediaTek — that's the gap.

**RENDER PROOF (lima working):** with the SMI workaround applied, headless weston `--renderer=gl`
reports `GL renderer: Mali450` (Mesa 25.0.7, GLES2), and `glmark2-es2-wayland` runs:
GL_RENDERER=Mali450; build/texture/shading/bump ~14 FPS, refract 3 FPS, **glmark2 Score: 10**.
Modest because Mali-450 is low-end + double composition (glmark2 surface → weston) + untuned
~500MHz clock. Confirms real shader execution / rasterization, not just driver bind.
(Tooling notes: board clock was 293 days in the past → apt "Release not valid yet"; fix with
`date -s`. glmark2-es2-drm needs a KMS card w/ connector (HDMI) — use headless weston + es2-wayland
for a display-less fps test. /dev/mem works via a pure-perl mmap+syscall devmem; busybox/devmem
not installable due to that clock issue + mirror lag.)

NB: my earlier manual /dev/mem power-ups were red herrings — they only powered MFG (never the
SMI/disp domain) and couldn't drive the CCF clock tree, so the GPU read 0 as an artifact, not the
real cause. The real cause is the SMI larb / disp domain.

## HDMI (separate issue, 2026-06-24) — needs a kernel rebuild

Symptom on mainline 6.1: `mediatek-drm-hdmi 14015000.hdmi: Failed to get HDMI PHY: -517`
(-517 = -EPROBE_DEFER), no output, no hotplug in dmesg. `14014000.dpi` + `14015000.hdmi` stuck
in `/sys/kernel/debug/devices_deferred`; `10209100.hdmi-phy` is UNBOUND.

**Root cause:** `# CONFIG_PHY_MTK_HDMI is not set` in frank's 6.1 build — the MediaTek HDMI PHY
driver isn't compiled, so the `hdmi-phy@10209100` provider never registers and the HDMI
controller defers forever. DT node is fine (`mediatek,mt7623-hdmi-phy`, status=okay). All deps
already on (`GENERIC_PHY=y`, `ARCH_MEDIATEK=y`, `OF=y`, `DRM_MEDIATEK_HDMI=y`). (Yocto/4.4 worked
because its BSP built the HDMI PHY in.)

**Fix (kernel rebuild — no runtime workaround possible, the driver doesn't exist in binary):**
```
scripts/config --file .config --enable PHY_MTK_HDMI   # =y recommended (HDMI ctrl is built-in)
make olddefconfig && grep PHY_MTK_HDMI .config        # CONFIG_PHY_MTK_HDMI=y
# rebuild uImage, copy to /<sdboot>/bananapi/bpi-r2/linux/uImage, reboot
```
menuconfig: Device Drivers → PHY Subsystem → MediaTek HDMI-PHY Driver. Add the line to frank's
bpi-r2 defconfig to make it permanent. After reboot 10209100.hdmi-phy binds, the -517 clears.

## TL;DR / VERDICT

- **The GPU hardware, its power rails, and the 12 V/1 A PSU are all GOOD.** Proven by
  booting a 2018 Yocto image whose ARM `mali-utgard` driver brings the GPU fully up on the
  *same board + same PSU*.
- **The lima `-EIO` ("mmu gpmmu dte write test fail") on mainline (6.6) is a pure software
  bug** — a MT7623 MFG power-domain **bring-up regression**, not config/DTB/hardware/power.
- **Precise failing step:** when the MFG power domain is enabled, its **SRAM power-up ACK
  never clears** (`MFG_PWR_CON` bit12 stays set, reg stuck at `0x100D` instead of `~0x000D`).
  The domain's power *switch* reports on, but internal logic/SRAM power never completes, so
  every Mali register reads `0x00000000` → lima's first register write-readback fails.
- **Next action:** diff the 4.4 BSP's MFG power-on sequence against mainline
  `drivers/soc/mediatek/mtk-scpsys.c` (mt2701 MFG `sram_pdn`/`sram_pdn_ack` handling).

## Systems under test

| | Kernel | GPU driver | Result | Access |
|---|---|---|---|---|
| frank-w mainline | `6.6.135-bpi-r2-main` | `lima` | **FAILS** (-EIO) | `ssh root@192.168.0.44` pw `bananapi` |
| 2018 Yocto Poky | `4.4.70-BPI-R2-Kernel` | `mali-utgard` (ARM blob) | **WORKS** | `ssh root@192.168.0.45` (no password) |

(IPs are DHCP; the Yocto image got a different lease. Hardware = BananaPi R2, MT7623N, Mali-450 MP4.)

## The failure (6.6 / lima)

```
lima 13040000.gpu: mmu gpmmu dte write test fail
lima: probe of 13040000.gpu failed with error -5      (-EIO)
```
`dte write test` = `lima_mmu_hw_init()` writes a known value to the MMU `DTE_ADDR` register and
reads it back. Readback is wrong (reads 0) → the GPU register block is not responding.

### Everything that was RULED OUT (all correct on 6.6)

- **Kernel config:** `DRM_LIMA=m`, `COMMON_CLK_MT2701_G3DSYS=y`, `MTK_SCPSYS=y`,
  `MTK_SCPSYS_PM_DOMAINS=y`, `RESET_CONTROLLER=y`, `REGULATOR_MT6323=y`,
  `PM_GENERIC_DOMAINS=y`. `lima.ko` vermagic matches running kernel.
- **DTB `gpu@13040000`:** `status="okay"`; compatible `mediatek,mt7623-mali`,`arm,mali-450`;
  `clocks` = `<&topckgen CLK_TOP_MMPLL(41)>` (bus), `<&g3dsys CLK_G3DSYS_CORE(1)>` (core);
  `clock-names`="bus core"; `resets=<&g3dsys 0>`; `power-domains=<&scpsys MFG(=2)>`;
  `mali-supply` = `vdd_fixed_vgpu` (fixed 1150 mV, frank's standard reg). Matches frank-w
  reference exactly.
- **Driver binding:** old `mtk-scpsys` driver is bound to `power-controller@10006000`
  (compatible `mediatek,mt7623-scpsys`/`mt2701-scpsys`) — matches frank's design ("power
  on/off via code", not the new data-driven pmdomain driver).
- **g3dsys @0x13000000** (`mediatek,mt7623-g3dsys`/`mt2701-g3dsys`) provides `#clock-cells`
  AND `#reset-cells` → it's a real reset provider; reset register reads **deasserted** (0).
- **lima resolves everything** (it reaches the dte test → no `-EPROBE_DEFER`): clocks,
  regulator, reset, and genpd all resolved.
- **lima DOES handle the reset** (frank 6.6 `lima_device.c`:
  `devm_reset_control_array_get_optional_shared()` + `reset_control_deassert()` after clocks).
  (NB: busybox `nm` on-device is broken and falsely showed "no reset symbols" — ignore it.)
- **The MFG power domain DOES power on.** genpd debugfs: `active_time: 2547 ms` over 11
  cycles (~230 ms each = the 200 ms autosuspend window); `PWR_STATUS` bit4 sets during probe.

### lima probe ordering (from frank 6.6 source)

`lima_pdev_probe()` runs **`lima_device_init()` (which does the MMU dte test) BEFORE
`pm_runtime_enable()`**, and uses `pm_runtime_set_active()` (no `pm_runtime_get_sync()`).
`lima_device_init()` itself: `lima_clk_init()` (enable bus+core clocks, `reset_control_deassert`)
→ `lima_regulator_init()` (`regulator_enable`) → IP init (MMU dte test). The genpd domain is
powered at attach (`genpd_dev_pm_attach` → `genpd_power_on`). So at the dte test instant:
**domain on, both clocks on, reset deasserted, regulator on** — and it still fails.

### MANUAL HARDWARE TEST (decisive, on 6.6 via /dev/mem)

Manually drove the scpsys MFG power-on sequence, enabled the `mfg_sel` core clock, confirmed
reset deasserted. `clk_summary` confirmed `mfg_sel` + `g3d_core` `enable=Y @ 500.5 MHz`.

- With **power + both clocks + reset all confirmed ON**, the Mali registers STILL read zero:
  - GP version `0x1304006c` = `0x00000000` (a hardwired ID — must be nonzero on a live core)
  - gpmmu `0x13043000` = 0, L2 `0x13041000` = 0, PMU `0x13042000` = 0
  - **No bus abort** — address decodes, block just returns 0.
- **SMOKING GUN:** `MFG_PWR_CON` (`0x10006214`) **SRAM ack bit12 (`0x1000`) never clears**,
  even with the clock running — stuck at `0x100D`, never reaches the fully-on `~0x000D`.
  The power switch acks on (`PWR_STATUS` bit4) but the SRAM/internal logic power-up doesn't
  complete. That is why the core is dark.
- Hardware was restored afterward (domain off, `mfg_sel` re-gated); lima reload reproduces the
  identical failure.

## Register reference (MT2701/MT7623 scpsys, base `0x10006000`)

| Reg | Addr | Notes |
|---|---|---|
| `MFG_PWR_CON` | `0x10006214` | off=`0x1F12`. bits: RST_B b0, ISO b1, PWR_ON b2, PWR_ON_2ND b3, CLK_DIS b4, SRAM_PDN b8–11 (`0xF00`), SRAM_PDN_ACK b12 (`0x1000`, read-only). fully-on target ≈ `0x000D`. |
| `PWR_STATUS` | `0x1000660c` | MFG = bit4 (`0x10`); ETH bit15; HIF bit16. |
| `PWR_STATUS_2ND` | `0x10006610` | second-tier power ack |
| `mfg_sel` mux | `0x10000050` (topckgen) | mux sel bits 16–18 (idx 1 = mmpll); gate bit 23 (set = **disabled**). |
| g3dsys | `0x13000000` | core clock gate + GPU reset; reset observed at `0x1300000c`=0 (deasserted). |

GPU block @ `0x13040000`: GP @+0x0, L2$0 @+0x1000, PMU @+0x2000, gpmmu @+0x3000;
GP_VERSION @ +0x6c. MT2701 power-domain index: **MFG = 2**.

## The WORKING reference (4.4 BSP / mali-utgard)

- `mali-utgard` driver **bound** to `13040000.mali`; `/dev/mali` present;
  `/sys/kernel/debug/mali/version` = **`Mali-450 MP`**; `pp0`–`pp3` (MP4).
- DT `mali@13040000`: compatible `arm,mali-450 arm,mali-utgard`; props include `clocks`,
  `clock-names`, `power-domains`, `vdd_g3d-supply`, **`larb`** (SMI local arbiter — absent in
  the mainline node), `operating-points`, `status`.
- Clocks: `mmpll`=416 MHz, `mfg_sel` **enabled** @416 MHz (note 6.6 ran mmpll @500.5 MHz).
- `/dev/mem` is blocked by `STRICT_DEVMEM` here, so the *working* `MFG_PWR_CON` value could not
  be read directly for a side-by-side. (No `devmem`/`gcc`/working python `mmap` on this image.)
- **Conclusion: GPU silicon + rails + PSU are fine.** The mainline failure is software.

### Rendering proof status (#1)
- **Driver-level: proven** (bound, MP4 detected, version register readable, `libMali.so`/
  `libGLESv2`/`libEGL` present).
- **Visually: yes** — the responsive ivi-shell + "drawing app" you saw on HDMI were weston's
  GLES demos (`weston-flower`/`smoke`/`simple-egl`) rendering through Mali.
- **Clean programmatic capture (GL_RENDERER + utilization counters): NOT obtained.** The 2018
  IVI `weston.service` crash-loops over SSH (`failed to restore keyboard mode` = seat/VT/input
  issue; also configured for `DSI-1`, not `HDMI-A-1`). To get the airtight counter proof: run a
  demo on the **physical console** (where weston stays up) and watch
  `/sys/kernel/debug/mali/utilization_pp` over SSH — it'll be nonzero under load.

### HDMI artifacting (#2) — display pipeline, NOT the GPU
Interlace/jiggling = scanout, not rendering. Evidence: kernel `WARNING:
mtk_drm_crtc_enable+0x394` (drm_crtc.h:1632) during modeset; weston configured for `DSI-1`
while on `HDMI-A-1`; `vcn18` regulator spam. The GPU renders a correct buffer; the MTK DRM
CRTC/RDMA→HDMI path mangles output (mode/timing mismatch or RDMA underrun). Cosmetic on this
throwaway image; ignore.

## Boot / deploy mechanics (learned the hard way)

- Board boots from **SD `mmcblk0`**: p1 vfat `/boot` (256 M), p2 ext4 `/` (6.1 G). eMMC =
  `mmcblk1` (separate, junk — do not let a leftover eMMC preloader win boot order).
- U-Boot boots a fixed path: `/boot/bananapi/bpi-r2/linux/uImage`, which is **FDT-combined**
  (`uImage` = `uImage_nodt` + appended dtb; size delta == dtb size). `uEnv.txt` present but
  empty. No `fw_printenv` on device.
- **frank kernel tarballs** (`bpi-r2_<ver>.tar.gz`) are a **kernel+modules upgrade pack only**:
  `BPI-BOOT/` (uImage + dtb) + `BPI-ROOT/lib/` (modules + firmware **only** — no libs, no
  binaries, no rootfs, no preloader/u-boot). **Not** flashable on their own.
- **Full images** (`*.img.gz`) are whole-device: preloader + U-Boot + partition table +
  rootfs. `dd` the whole device → self-consistent boot chain, no manual kernel/dtb picking.
  This is the clean path; hotswapping a kernel pack onto an existing U-Boot caused mismatches.
- rootfs is **merged-usr** → modules go to `/usr/lib/modules`; `/lib`→`usr/lib` symlink.
- "No working init found" panic (when hotswapping the 6.1 pack) = the 6.1 kernel enumerated
  SD/eMMC in a different order, so `root=/dev/mmcblk0p2` landed on the eMMC junk. Full-image
  flashes set root by PARTUUID and avoid this.
- Always `sync` + clean `umount` before pulling the card (the device's standalone `sync`
  binary is broken — use `sync` the shell builtin or `echo s > /proc/sysrq-trigger`).
- **`dd` reading a gzip pipe needs `iflag=fullblock`** or `skip`/`count` miscount partial
  pipe reads (this is what made me briefly think an image was truncated — it wasn't).

## Asset inventory (in mali-gpu-bringup/)

| File | Type | Status |
|---|---|---|
| `2018-...-Yocto-Poky-wayland-mali-gpu-...img.zip` | full image | **WORKS** (ARM Mali, kernel 4.4) |
| `bpi-r2_6.6.135-main.tar.gz` (old-fails/) | kernel pack | the lima `-EIO` baseline |
| `bpi-r2_6.1.152-main.tar.gz` | kernel pack | DTB has mali node `status=okay`; hotswap → init panic |
| `bpi-r2_6.12.82-main.tar.gz` (old-fails/) | kernel pack | untested |
| `bpi-r2_5.9.0-rc8.tar.gz` | kernel pack | untested |
| `old-fails/bpi-r2_bookworm_5.15.189-main.img.gz` | full image | **BROKEN: no uImage in boot partition** |
| `old-fails/bpi-r2_trixie_5.15.196-main_sdmmc.img.gz` | full image | **BROKEN: no uImage in boot partition** |
| `old-fails/bpi-r2_bookworm_6.12.39-main.img.gz` | full image | gz OK, boot untested (6.12 = newer than 6.6, lima likely also broken) |
| `old-fails/bpi-r2_trixie_6.12.58-main_sdmmc.img.gz` | full image | gz integrity test not finished; untested |

Both 5.15 full images are unusable for the regression test (gz intact, but packaged with no
kernel). A real 5.x bracket would need a complete image (re-download) or grafting a 5.x
`uImage`+modules onto one of these (they have working bootloader + rootfs, just no kernel).

## SOURCE DIFF RESULTS (2026-06-24) — ruled out the obvious culprits

- **scpsys MFG handling is IDENTICAL** between BPI 4.4 BSP and frank-6.6 `mtk-scpsys.c`:
  `[MT2701_POWER_DOMAIN_MFG] = { .sta_mask=PWR_STATUS_MFG, .ctl_offs=SPM_MFG_PWR_CON,
  .sram_pdn_bits=GENMASK(11,8), .sram_pdn_ack_bits=GENMASK(12,12), .clk_id={CLK_MFG},
  .active_wakeup=true }` — no bus-prot, no reset, no larb. Power-on enables clocks → clears
  SRAM pdn → polls ack. **NOT the regression.** And since lima reaches the dte test,
  `genpd_power_on(MFG)` succeeded → the earlier "stuck SRAM ack" was an artifact of my manual
  poke (cleared SRAM-pdn before the clock was running). Real driver powers MFG fine.
- **Clock chain is fine.** `clk-mt2701-g3d.c`: `GATE_G3D(CLK_G3DSYS_CORE,"g3d_core","mfg_sel",0)`
  — g3d_core's PARENT is `mfg_sel` (setclr gate, regs sta=0x0/set=0x4/clr=0x8, bit0). So lima
  enabling its "core" clock pulls `mfg_sel`→`mmpll` via CCF. GPU is clocked at the dte instant.
- **Static reset is fine** — g3dsys reset reg reads deasserted with and without lima.

### Remaining hypothesis: probe-ordering / genpd power TIMING
All obvious culprits ruled out → suspect lima's probe assumption. lima does MMU init
(`lima_device_init`) **before** `pm_runtime_enable()`, via `pm_runtime_set_active()` and **no
`pm_runtime_get_sync()`** — i.e. it assumes MFG is already powered at probe. 4.4 mali-utgard
powers the GPU explicitly in its own probe ("power on/off via code"). If mtk genpd in this 6.6
config does NOT power MFG *at attach* (the genpd active_time observed may be the post-probe
200ms autosuspend window, NOT the dte instant), the dte test runs against a dark domain → 0.
NB: 4.4 mali node has NO `resets` and HAS `larb`; 6.6 node has `resets=<&g3dsys 0>`, no larb.

This is invisible in static source — needs LIVE confirmation on a lima kernel.

## Next steps

1. **Need a live LIMA kernel** (6.6 or target) that's rebuildable / has ftrace+dynamic_debug.
   Confirm whether MFG (`PWR_STATUS` bit4) is actually ON at the dte instant (ftrace
   `genpd_power_on`/`scpsys_power_on`/`lima_mmu_hw_init`, or add `dev_err` dumping the GPU ID +
   clk/reset/PWR_STATUS right before the dte write).
2. **Candidate fix to test:** make lima `pm_runtime_get_sync()` (or `pm_runtime_resume_and_get`)
   before IP/MMU init, OR mark the MFG genpd / `mfg_sel` to be on during probe. Rebuild lima.ko
   (or the kernel) and retest the dte.
3. (NOT needed anymore) Yocto/4.4 board — done with it.
4. (optional) Airtight render proof on 4.4: physical-console weston + watch
   `/sys/kernel/debug/mali/utilization_pp`.
