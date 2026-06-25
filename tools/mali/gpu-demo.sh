#!/bin/sh
# gpu-demo.sh — one-shot Mali-450 graphics demo for the BananaPi R2 (MT7623), lima GPU.
#
#   Compositor / window manager : weston   (a real Wayland desktop with a panel)
#   GPU eye-candy / benchmark    : glmark2-es2-wayland  (GL_RENDERER: Mali450)
#   Game                         : neverball  (3D marble-tilt, native Wayland, GLES2)
#   Bonus game                   : chromium-bsu (scrolling shooter; on the panel)
#
# Run it as root on the board. With an HDMI monitor plugged in it brings up the
# desktop and auto-launches the game. With no monitor it prints a headless GPU proof.
# Everything here is GLES2-only friendly — the Mali-450 has no desktop GL 3.x, so
# heavier games (e.g. modern SuperTux) are deliberately avoided.
set -eu

log()  { printf '\033[1;32m[demo]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[demo]\033[0m %s\n' "$*" >&2; }

[ "$(id -u)" = 0 ] || { warn "run me as root (need apt + DRM/seat access)"; exit 1; }

# 1. Clock — apt refuses repo signatures when the RTC is in the past ("Release is
#    not valid yet"). Only fix it if it's clearly bogus, so a correctly-set board
#    isn't dragged backwards.
if [ "$(date +%s)" -lt 1750000000 ]; then        # < 2025-06-15
    warn "clock looks wrong ($(date)); setting a sane value so apt works"
    date -s "2026-06-25 19:00:00" >/dev/null 2>&1 || true
fi

# 2. Packages — idempotent. Skip apt entirely when everything is already present.
PKGS="weston glmark2-es2-wayland neverball chromium-bsu"
need=""
for p in $PKGS; do dpkg -s "$p" >/dev/null 2>&1 || need="$need $p"; done
if [ -n "$need" ]; then
    log "installing:$need"
    apt-get update -o Acquire::Check-Valid-Until=false >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends $need
else
    log "all packages already installed"
fi

# 3. Wayland runtime dir
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
mkdir -p "$XDG_RUNTIME_DIR"; chmod 700 "$XDG_RUNTIME_DIR"

# 3b. Silence the GPU debug flood. This board boots with drm.debug=0x7 on the
#     kernel cmdline, so DRM traces every ioctl; with a 115200-baud serial console
#     (console=ttyS0) that console I/O stalls the whole kernel and the desktop
#     crawls. Turn DRM debug off and keep debug spew off the console. (Runtime
#     only — it's baked into the cmdline, so this re-applies every boot.)
[ -w /sys/module/drm/parameters/debug ] && echo 0 > /sys/module/drm/parameters/debug || true
[ -w /proc/sys/kernel/printk ] && echo 4 > /proc/sys/kernel/printk || true

# 4. A small weston desktop with clickable launchers (icons all ship with weston)
INI="$XDG_RUNTIME_DIR/weston-demo.ini"
cat > "$INI" <<'WINI'
[core]
idle-time=0
xwayland=false

[shell]
background-color=0xff141428
panel-position=bottom
animation=zoom

[launcher]
icon=/usr/share/weston/icon_window.png
path=/usr/games/neverball

[launcher]
icon=/usr/share/weston/icon_window.png
path=/usr/games/chromium-bsu

[launcher]
icon=/usr/share/weston/icon_flower.png
path=/usr/bin/glmark2-es2-wayland

[launcher]
icon=/usr/share/weston/icon_terminal.png
path=/usr/bin/weston-terminal
WINI

SOCK=wayland-demo
WLOG=/var/log/weston-demo.log

# 5. Monitor connected?  ->  full desktop + game.   Not connected?  ->  GPU proof.
HDMI_ST=$(cat /sys/class/drm/card0/card0-HDMI-A-1/status 2>/dev/null || echo unknown)

if [ "$HDMI_ST" = connected ]; then
    log "HDMI connected — starting weston on the display…"
    pkill -f "weston .*$SOCK" 2>/dev/null || true; sleep 1
    # seatd grants DRM/seat access even over SSH and handles the VT itself, so no
    # --tty is needed (weston 14 rejects --tty=N as an unknown option and aborts).
    setsid weston --backend=drm --socket="$SOCK" --config="$INI" \
        >"$WLOG" 2>&1 &
    i=0
    while [ ! -S "$XDG_RUNTIME_DIR/$SOCK" ] && [ "$i" -lt 30 ]; do sleep 0.5; i=$((i+1)); done
    if [ ! -S "$XDG_RUNTIME_DIR/$SOCK" ]; then
        warn "weston didn't come up — last lines of $WLOG:"; tail -n 20 "$WLOG" >&2; exit 1
    fi
    log "launching neverball on the GPU…"
    WAYLAND_DISPLAY="$SOCK" SDL_VIDEODRIVER=wayland setsid /usr/games/neverball \
        >/var/log/neverball-demo.log 2>&1 &
    log "READY — the monitor shows the weston desktop with neverball running."
    log "  panel (bottom): neverball · chromium-bsu · glmark2 (GPU benchmark) · terminal"
    log "  stop everything with:  pkill weston"
else
    warn "no HDMI monitor detected (HDMI-A-1: $HDMI_ST)."
    warn "plug a monitor into the board's HDMI port and re-run this script for the desktop+game."
    warn "meanwhile — headless GPU proof (renders offscreen through lima):"
    pkill -f "weston .*wl-hl" 2>/dev/null || true; sleep 1
    setsid weston --backend=headless --renderer=gl --width=800 --height=600 \
        --socket=wl-hl >/tmp/weston-hl.log 2>&1 &
    sleep 4
    WAYLAND_DISPLAY=wl-hl glmark2-es2-wayland -b build -b texture -b shading 2>&1 \
        | grep -iE "GL_RENDERER|GL_VERSION|glmark2 Score" || true
    pkill -f "weston .*wl-hl" 2>/dev/null || true
fi
