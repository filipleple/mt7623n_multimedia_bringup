# Mali-450 / lima SMI-larb fix for BPI-R2 (MT7623) — install guide

## What this fixes
Mainline `lima` on MT7623 fails to bring up the Mali-450:
```
lima 13040000.gpu: mmu gpmmu dte write test fail
lima: probe of 13040000.gpu failed with error -5   (-EIO)
```
**Root cause:** the GPU reaches the system bus through MediaTek's **SMI larb**, which
sits in the **disp/MM power domain**. The old `mali-utgard` driver powered it
(`larb=<&larb0>` + `mtk_smi_larb_get`); mainline `lima` has no larb handling, so with
the disp/MM domain off the GPU register block is unreachable → every register reads 0.

This runtime workaround pins the SMI-common + its larb powered, then (re)loads lima.

## Files
- `mali-smi-fixup.sh`  → install to `/usr/local/sbin/mali-smi-fixup.sh` (chmod +x)
- `mali-gpu.service`   → install to `/etc/systemd/system/mali-gpu.service`

## Install (on the board, as root)
```sh
install -m 0755 mali-smi-fixup.sh /usr/local/sbin/mali-smi-fixup.sh
install -m 0644 mali-gpu.service  /etc/systemd/system/mali-gpu.service
systemctl daemon-reload
systemctl enable --now mali-gpu.service
# verify
systemctl status mali-gpu.service --no-pager
ls /dev/dri/            # expect card0 + renderD128
dmesg | grep -i "Initialized lima"
```

## Quick manual test (no install)
```sh
echo on > /sys/bus/platform/devices/1000c000.smi/power/control
echo on > /sys/bus/platform/devices/14010000.larb/power/control
modprobe -r lima; modprobe lima
```

## Notes / gotchas (for a fresh board)
- Addresses `1000c000.smi` and `14010000.larb` are **MT7623-specific**. Confirm with:
  `ls /sys/bus/platform/devices/ | grep -E 'smi|larb'` and check which larb is in the
  `disp` domain via `/sys/kernel/debug/pm_genpd/pm_genpd_summary`.
- If the board clock is wrong (common on first boot — RTC unset), `apt` fails with
  "Release file is not valid yet". Fix first: `date -s "YYYY-MM-DD HH:MM:SS"`.
- Verify rendering (headless, no monitor needed):
  ```sh
  apt-get install -y --no-install-recommends weston glmark2-es2-wayland
  export XDG_RUNTIME_DIR=/run/user/0; mkdir -p $XDG_RUNTIME_DIR; chmod 700 $XDG_RUNTIME_DIR
  weston --backend=headless --renderer=gl --socket=wl-hl >/tmp/weston.log 2>&1 &
  WAYLAND_DISPLAY=wl-hl glmark2-es2-wayland   # GL_RENDERER: Mali450
  ```

## Proper upstream fix (instead of this workaround)
Teach lima to power the GPU's SMI larb on MediaTek: add `larb = <&larb0>` (the
disp-domain SMI larb, `14010000`) to the gpu node and have lima `mtk_smi_larb_get()` /
device-link it (as `mtk-drm` / `mtk-vcodec` do), or add a genpd device-link so runtime
PM keeps the SMI powered while the GPU is active. Submit against frank-w's tree / lima.
See `notes_mali.md` for the full diagnosis.
