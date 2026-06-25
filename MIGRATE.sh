#!/bin/bash
# Reorganize this workspace into the tracked structure (see README.md).
# REVIEW BEFORE RUNNING. Moves are in-place (instant, same filesystem). Big/binary/
# external things go under artifacts/ (gitignored); only docs/scripts/patches/RE are kept.
# Idempotent-ish: re-running is safe (missing sources are skipped).
#
#   bash MIGRATE.sh          # do the reorg
#   git init && git add -A && git status   # then inspect what gets tracked
set -uo pipefail
cd "$(dirname "$0")"
m(){ mv -v "$@" 2>/dev/null || true; }   # tolerant move

echo "==> 1. create tree"
mkdir -p docs/mali docs/vpu kernel/patches tools/mali tools/vpu analysis/vpu reference \
         artifacts/blobs artifacts/images artifacts/kernel-src artifacts/builds artifacts/misc

echo "==> 2. docs (tracked)"
m notes_mali.md mali-smi-fix.README.md docs/mali/
m notes.md docs/
m vpu-bringup/VPU_STATUS.md                       docs/vpu/STATUS.md
m vpu-bringup/MT7623N_VPU_RESEARCH_BRIEFING.md    docs/vpu/research-briefing.md
m vpu-bringup/PORT_NOTES_videocodec_mt7623.md     docs/vpu/port-notes.md

echo "==> 3. tools (tracked)"
m mali-smi-fixup.sh mali-gpu.service tools/mali/
m vpu-bringup/tools/* tools/vpu/

echo "==> 4. RE scripts (tracked); strings/disasm are gitignored even if moved"
m vpu-bringup/vpu-artifacts/analysis/* analysis/vpu/

echo "==> 5. kernel: extract our commits as patches + copy the shim source"
if [ -d vpu-bringup/BPI-Router-Linux/.git ]; then
  # adjust the base (76d316217^ = parent of the lima commit) if frank-w's branch moved
  git -C vpu-bringup/BPI-Router-Linux format-patch 76d316217^..HEAD \
      -o "$PWD/kernel/patches" 2>/dev/null \
    && echo "   patches written to kernel/patches/" \
    || echo "   !! format-patch failed — set the base in kernel/README.md and redo"
  cp -a vpu-bringup/BPI-Router-Linux/drivers/misc/mtk-vcodec-shim kernel/ 2>/dev/null || true
fi
m patch-workspace/*.patch kernel/patches/

echo "==> 6. artifacts/ (GITIGNORED): blobs / images / kernel trees / builds / misc"
m vpu-bringup/vpu-artifacts/*                      artifacts/blobs/
m vpu-bringup/2017-0210-bpi-r2-android6            artifacts/images/
m ./*.zip ./*.deb ./*.img ./*.img.gz ./*.tar.gz    artifacts/images/
m ./*.dtb ./*.pdf vpu-bringup/*.pdf                artifacts/misc/
m uboot.log log-retry.log                          artifacts/misc/
m builds extract61 old-fails BPI-BOOT BPI-ROOT     artifacts/builds/
m vpu-bringup/builds/*                             artifacts/builds/
m vpu-bringup/BPI-Router-Linux vpu-bringup/bpi-r2-bsp-4.4  artifacts/kernel-src/
m vpu-bringup/videocodec-mt7623                    artifacts/misc/
m patch-workspace                                  artifacts/misc/

echo "==> 7. prune emptied dirs"
rmdir vpu-bringup/tools vpu-bringup/vpu-artifacts/analysis vpu-bringup/vpu-artifacts \
      vpu-bringup/builds vpu-bringup 2>/dev/null || true

echo "==> 8. OPTIONAL junk deletion (unrelated Baidu netdisk client, 234M) — uncomment:"
echo "   # rm -f artifacts/images/baidunetdisk_*.deb"

echo
echo "DONE. Now:  git init && git add -A && git status   (artifacts/ should NOT appear)"
echo "Then write checksums:  sha256sum artifacts/blobs/* > artifacts/blobs/SHA256SUMS  (already exists)"
