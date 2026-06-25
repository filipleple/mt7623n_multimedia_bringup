# MT7623N / BananaPi BPI-R2 — multimedia bring-up

Reverse-engineering and enabling the BPI-R2 (MediaTek MT7623N) multimedia blocks on a
**mainline (6.12) kernel** by reusing prebuilt vendor userspace where practical.

Two efforts, one board, one kernel branch:

- **GPU (Mali-450 / lima)** — ✅ working: kmscube over HDMI. The fix powers the GPU's SMI
  local arbiter via a PM device-link. See `docs/mali/`.
- **VPU (H.264/etc hardware decoder)** — 🚧 in progress: a `/dev/Vcodec` kernel shim +
  bionic chroot get the prebuilt MTK blobs loaded and running; one blocker remains
  (MediaTek's M4U IOMMU). See **`docs/vpu/STATUS.md`** (start here).

## Layout

| Path | What |
|------|------|
| `docs/mali/`, `docs/vpu/` | All narrative docs / findings. `docs/vpu/STATUS.md` is the VPU entry point. |
| `kernel/` | Our kernel changes as **patches** (`patches/`) + the `mtk-vcodec-shim` driver source. NOT the kernel tree. See `kernel/README.md`. |
| `tools/mali/`, `tools/vpu/` | Scripts + test harnesses (chroot runner, register/API probes, NDK build image, lima service/fixup). |
| `analysis/vpu/` | Reverse-engineering scripts (capstone disassembly, ioctl decoding). |
| `reference/ARTIFACTS.md` | **Provenance + checksums** for every large external artifact — how to re-obtain the blobs, images, kernel trees, datasheet. |
| `artifacts/` | **Untracked** (`.gitignore`). All blobs / images / kernel clones / build outputs live here. Nothing here is committed. |

## Working with this repo

- **Don't commit blobs/builds.** Put anything large/binary/external under `artifacts/`; it's
  ignored wholesale. If you need it tracked, it's probably a doc/script/patch instead.
- **Kernel:** clone the base tree per `kernel/README.md`, apply `kernel/patches/`, build.
- **Reproduce the artifacts:** follow `reference/ARTIFACTS.md` (extract blobs from the Android
  image, clone the kernel, etc.).
