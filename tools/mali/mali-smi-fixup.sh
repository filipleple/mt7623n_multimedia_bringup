#!/bin/sh
# mali-smi-fixup.sh
# Workaround for mainline lima failing to bring up the MT7623 (BPI-R2) Mali-450:
# the GPU reaches the bus through MediaTek's SMI larb, which lives in the disp/MM
# power domain. Mainline lima never powers it, so the GPU register block is dark
# and lima's probe fails with "mmu gpmmu dte write test fail" / -EIO.
#
# Pinning the SMI-common + its larb to runtime-PM "on" keeps the disp/MM domain
# powered; reloading lima then lets it probe successfully.
set -eu

# SMI-common + the disp-domain SMI larb (addresses are MT7623-specific).
for d in 1000c000.smi 14010000.larb; do
    ctrl="/sys/bus/platform/devices/$d/power/control"
    [ -e "$ctrl" ] && echo on > "$ctrl" || echo "warn: $ctrl missing" >&2
done

# Re-probe lima now that the SMI path is powered.
modprobe -r lima 2>/dev/null || true
modprobe lima

# Optional: report result
if [ -e /dev/dri/card0 ] || [ -e /dev/dri/renderD128 ]; then
    echo "mali-smi-fixup: lima up ($(ls /dev/dri 2>/dev/null | tr '\n' ' '))"
else
    echo "mali-smi-fixup: lima did NOT come up" >&2
fi
