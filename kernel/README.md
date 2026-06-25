# Kernel changes

We do **not** vendor the kernel tree (it's a 1GB+ external git repo). Our changes are kept
as patches + the standalone driver source, applied onto a documented base.

## Base
- Tree: **frank-w `BPI-Router-Linux`**, branch `6.12_bpi-r2` (mainline-based 6.12.x).
- Our working branch: `6.12_bpi-r2_vpu`.
- Clone it under `artifacts/kernel-src/` (see `reference/ARTIFACTS.md`).

## Patches (`patches/`)
`git format-patch` of our commits on top of the base, in order:
1. `drm/lima: power the MediaTek SMI larb on MT7623` (GPU — enables Mali-450 bus access).
2. `arch/.../mt7623n_evb_fwu_defconfig: enable PHY_MTK_HDMI`.
3. `build.sh: fix prepare_SD modules_install for out-of-tree builds`.
4. `build.sh: set LOCALVERSION in prepare_SD to match kernel vermagic`.
5. `misc: mtk-vcodec-shim: add MT7623 /dev/Vcodec shim` (VPU — also mirrored in `mtk-vcodec-shim/`).

Apply: `git am ../path/to/kernel/patches/*.patch` on the base branch.
(If the base SHA has moved, regenerate with `git format-patch <base>..HEAD -o kernel/patches`.)

## mtk-vcodec-shim/
Standalone copy of the `/dev/Vcodec` shim driver (also added by patch #5) for review and
out-of-tree reference. See `docs/vpu/` for what it does and the remaining M4U work.

## Build
frank-w `build.sh` (the two build.sh patches fix out-of-tree `modules_install` + the
`LOCALVERSION` vermagic mismatch — cherry-pick both alongside the shim).
