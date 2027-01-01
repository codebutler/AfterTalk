#!/usr/bin/env bash
#
# test-wayland-headless.sh — Live headless Wayland (Sway / wlroots) multi-window
# verification and screenshot harness for AfterTalkGUI on Linux.
#
# Usage:
#   ./scripts/test-wayland-headless.sh [options]
#
# Options:
#   --out <path>          Output PNG path for the live Sway grim capture
#                         (default: /tmp/wayland-sway-multiwindow.png)
#   --out-dark <path>     Optional second output PNG path for Dark mode (--docker --hero)
#   --nautilus-out <path> Output PNG path for the standalone transparent-corner
#                         Ubuntu Files (Nautilus) window capture in --hero mode
#                         (default: website/public/gui/<appearance>/linux-nautilus-mounted.png)
#   --hero                Capture the 4-window README/website hero layout matching
#                         docs/screenshots/aftertalk-action.png (2720x1530 HiDPI)
#                         with real GNOME Files (Nautilus) showing Quadra 800 HD,
#                         plus standalone window-only Nautilus PNGs for docs
#   --appearance <mode>   Platinum appearance for --hero: light (default) or dark
#   --skip-build          Skip `swift build` and `swift test --filter SwiftImGuiTests`
#   --docker              Run inside an Ubuntu 24.04 Swift 6.4.4 Docker container
#                         (for macOS hosts or Linux machines without SDL3/Sway)
#   --help                Show this help message
#
# What it verifies (with zero Sway window rules):
#   1. SDL3 selects the native `wayland` video driver (never XWayland).
#   2. Multiple native Wayland `xdg_shell` windows exist with `app_id == "aftertalk"`.
#   3. Resizable windows (`Macintosh HD`, `AfterTalk`) tile normally (`type == "con"`).
#   4. Fixed-size windows (`SimpleText Info`) auto-float
#      in Sway (`type == "floating_con"`).
#   5. Overflowing Toolbar `xdg_popup` menu renders cleanly and `grim` captures
#      a non-blank PNG screenshot of the live compositor output.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_PATH="/tmp/wayland-sway-multiwindow.png"
OUT_DARK_PATH=""
NAUTILUS_OUT_PATH=""
HERO_MODE=0
APPEARANCE="light"
SKIP_BUILD=0
USE_DOCKER=0
SDL3_VERSION="${SDL3_VERSION:-3.2.8}"
# Checksum of the release archive; set it too when overriding SDL3_VERSION.
SDL3_SHA256="${SDL3_SHA256:-13388fabb361de768ecdf2b65e52bb27d1054cae6ccb6942ba926e378e00db03}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)
      OUT_PATH="$2"
      shift 2
      ;;
    --out-dark)
      OUT_DARK_PATH="$2"
      shift 2
      ;;
    --nautilus-out)
      NAUTILUS_OUT_PATH="$2"
      shift 2
      ;;
    --hero)
      HERO_MODE=1
      shift
      ;;
    --appearance)
      APPEARANCE="$2"
      shift 2
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --docker)
      USE_DOCKER=1
      shift
      ;;
    -h|--help)
      sed -n '3,24p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Docker wrapper mode (for macOS or Linux hosts without Sway/SDL3 installed)
# ---------------------------------------------------------------------------
if [[ "$USE_DOCKER" == "1" ]]; then
  command -v docker >/dev/null 2>&1 || { echo "Error: docker not found" >&2; exit 1; }
  mkdir -p "$(dirname "$OUT_PATH")"
  OUT_ABS="$(cd "$(dirname "$OUT_PATH")" && pwd)/$(basename "$OUT_PATH")"
  OUT_DIR="$(dirname "$OUT_ABS")"
  OUT_BASE="$(basename "$OUT_ABS")"

  INNER_FLAGS=(--out "/out/${OUT_BASE}")
  [[ "$HERO_MODE" == "1" ]] && INNER_FLAGS+=(--hero --appearance "$APPEARANCE")
  [[ "$SKIP_BUILD" == "1" ]] && INNER_FLAGS+=(--skip-build)

  SECOND_RUN_CMD=""
  if [[ -n "$OUT_DARK_PATH" ]]; then
    mkdir -p "$(dirname "$OUT_DARK_PATH")"
    OUT_DARK_ABS="$(cd "$(dirname "$OUT_DARK_PATH")" && pwd)/$(basename "$OUT_DARK_PATH")"
    OUT_DARK_BASE="$(basename "$OUT_DARK_ABS")"
    if [[ "$(dirname "$OUT_DARK_ABS")" != "$OUT_DIR" ]]; then
      echo "Error: --out and --out-dark must be in the same directory when using --docker" >&2
      exit 2
    fi
    SECOND_RUN_CMD="./scripts/test-wayland-headless.sh --out \"/out/${OUT_DARK_BASE}\" --hero --appearance dark --skip-build"
  fi

  HERO_APT_PKGS=""
  DOCKER_EXTRA_ARGS=()
  if [[ "$HERO_MODE" == "1" ]]; then
    HERO_APT_PKGS="swaybg waybar nautilus fuse3 yaru-theme-gtk yaru-theme-icon ubuntu-wallpapers fonts-ubuntu adwaita-icon-theme gsettings-desktop-schemas dconf-cli dconf-gsettings-backend dbus shared-mime-info librsvg2-common xdg-user-dirs"
    DOCKER_EXTRA_ARGS=(--cap-add SYS_ADMIN --device /dev/fuse)
  fi

  echo "==> Running headless Wayland (Sway) verification in Docker (swift:6.4.4-noble)..."
  docker run --rm \
    ${DOCKER_EXTRA_ARGS[@]+"${DOCKER_EXTRA_ARGS[@]}"} \
    -v "$ROOT_DIR":/src \
    -v "$OUT_DIR":/out \
    -v aftertalk-wayland-build:/src/.build \
    -v aftertalk-wayland-sdl3:/opt/sdl3-cache \
    -w /src \
    -e SDL3_VERSION="$SDL3_VERSION" \
    -e SDL3_SHA256="$SDL3_SHA256" \
    swift:6.4.4-noble \
    bash -euo pipefail -c "
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      apt-get install -y -qq --no-install-recommends \
        ca-certificates curl cmake ninja-build pkg-config python3 \
        sway grim fonts-dejavu-core \
        libgl1-mesa-dri libegl-mesa0 libgl-dev libgles2-mesa-dev \
        libwayland-dev wayland-protocols libxkbcommon-dev \
        libx11-dev libxext-dev libxrandr-dev libxi-dev libxfixes-dev libxcursor-dev \
        libdbus-1-dev libfuse3-dev libpng-dev ${HERO_APT_PKGS} >/dev/null

      if [[ ! -f /opt/sdl3-cache/lib/pkgconfig/sdl3.pc ]]; then
        echo '==> Building SDL ${SDL3_VERSION} into cached volume...'
        curl -fsSL https://github.com/libsdl-org/SDL/releases/download/release-${SDL3_VERSION}/SDL3-${SDL3_VERSION}.tar.gz \
          -o /tmp/sdl3.tar.gz
        echo '${SDL3_SHA256}  /tmp/sdl3.tar.gz' | sha256sum -c -
        tar -xzf /tmp/sdl3.tar.gz -C /tmp
        cmake -S /tmp/SDL3-${SDL3_VERSION} -B /tmp/sdl3-build -G Ninja \
          -DCMAKE_BUILD_TYPE=Release \
          -DCMAKE_INSTALL_PREFIX=/usr/local \
          -DSDL_WAYLAND=ON -DSDL_X11=ON -DSDL_OPENGL=ON \
          -DSDL_TESTS=OFF -DSDL_EXAMPLES=OFF >/dev/null
        cmake --build /tmp/sdl3-build -j >/dev/null
        DESTDIR=/opt/sdl3-install cmake --install /tmp/sdl3-build >/dev/null
        cp -a /opt/sdl3-install/usr/local/. /opt/sdl3-cache/
        rm -rf /tmp/SDL3-${SDL3_VERSION} /tmp/sdl3-build /opt/sdl3-install
      fi
      cp -a /opt/sdl3-cache/. /usr/local/
      ldconfig

      ./scripts/test-wayland-headless.sh ${INNER_FLAGS[*]}
      ${SECOND_RUN_CMD}
    "
  echo "==> Live Wayland screenshot saved to: $OUT_ABS"
  [[ -n "$OUT_DARK_PATH" ]] && echo "==> Live Wayland dark screenshot saved to: $OUT_DARK_ABS"
  if [[ "$HERO_MODE" == "1" ]]; then
    echo "==> Standalone Nautilus screenshot saved to: $ROOT_DIR/website/public/gui/${APPEARANCE}/linux-nautilus-mounted.png"
    [[ -n "$OUT_DARK_PATH" ]] && echo "==> Standalone Nautilus dark screenshot saved to: $ROOT_DIR/website/public/gui/dark/linux-nautilus-mounted.png"
  fi
  exit 0
fi

# ---------------------------------------------------------------------------
# Native Linux headless Sway verification
# ---------------------------------------------------------------------------
if [[ "$(uname -s)" != "Linux" ]]; then
  echo "Error: Native headless Wayland testing requires Linux. Re-run with --docker on macOS." >&2
  exit 1
fi

for cmd in sway swaymsg grim python3 pkg-config; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Error: required tool '$cmd' not found" >&2; exit 1; }
done

cd "$ROOT_DIR"

if [[ "$SKIP_BUILD" != "1" ]]; then
  if ! pkg-config --exists sdl3; then
    echo "Error: sdl3.pc not found via pkg-config. Install SDL3 or run with --docker." >&2
    exit 1
  fi
  echo "==> Building AfterTalkGUI (Linux)..."
  swift build --product AfterTalkGUI
  if [[ "$HERO_MODE" != "1" ]]; then
    echo "==> Running SwiftImGuiTests (Linux)..."
    swift test --filter "SwiftImGuiTests|AfterTalkGUITests"
  fi
fi

GUI_BIN="$ROOT_DIR/.build/debug/AfterTalkGUI"
if [[ ! -x "$GUI_BIN" ]]; then
  echo "Error: AfterTalkGUI binary not found at $GUI_BIN" >&2
  exit 1
fi

WORK_DIR="$(mktemp -d /tmp/aftertalk-wayland.XXXXXX)"
RUNTIME_DIR="$WORK_DIR/runtime"
mkdir -p "$RUNTIME_DIR" "$(dirname "$OUT_PATH")"
chmod 700 "$RUNTIME_DIR"

SWAY_LOG="$WORK_DIR/sway.log"
APP_LOG="$WORK_DIR/aftertalk.log"
SWAY_CFG="$WORK_DIR/sway.conf"

if [[ "$HERO_MODE" == "1" ]]; then
  if [[ "$APPEARANCE" == "dark" ]]; then
    WALLPAPER_PATH="/usr/share/backgrounds/ubuntu-wallpaper-d.png"
    BG_SPEC="#2c001e solid_color"
  else
    WALLPAPER_PATH="/usr/share/backgrounds/warty-final-ubuntu.png"
    BG_SPEC="#77216f solid_color"
  fi
  if [[ -f "$WALLPAPER_PATH" ]] && command -v swaybg >/dev/null 2>&1; then
    BG_SPEC="${WALLPAPER_PATH} fill"
  fi

  # Authentic Ubuntu 24.04 GNOME dark top panel via native Wayland Waybar (26px height,
  # matching macOS's 26pt menu bar so hero window geometry is pixel-identical).
  WAYBAR_CFG="$WORK_DIR/waybar.jsonc"
  WAYBAR_CSS="$WORK_DIR/waybar.css"
  WAYBAR_ICONS="$WORK_DIR/panel-icons"
  mkdir -p "$WAYBAR_ICONS"
  python3 - "$WAYBAR_ICONS" <<'PY'
import os, re, sys
out = sys.argv[1]
sources = {
    "net.svg": "/usr/share/icons/Yaru/scalable/devices/network-wired-symbolic.svg",
    "vol.svg": "/usr/share/icons/Yaru/scalable/status/audio-volume-high-symbolic.svg",
    "pwr.svg": "/usr/share/icons/Yaru/scalable/actions/system-shutdown-symbolic.svg",
}
for dest_name, src in sources.items():
    if os.path.exists(src):
        svg = open(src, "r", encoding="utf-8").read()
        # Recolor symbolic gray strokes/fills to crisp Ubuntu top-bar white (#f2f2f2)
        svg = re.sub(r'fill="(?!none)[^"]+"', 'fill="#f2f2f2"', svg)
        svg = re.sub(r'fill:(?!none)[^;"]+', 'fill:#f2f2f2', svg)
        svg = re.sub(r'color:[^;"]+', 'color:#f2f2f2', svg)
        open(os.path.join(out, dest_name), "w", encoding="utf-8").write(svg)
PY

  cat > "$WAYBAR_CFG" <<EOF
{
  "layer": "top",
  "position": "top",
  "height": 26,
  "spacing": 0,
  "modules-left": ["custom/ws-active", "custom/ws-inactive"],
  "modules-center": ["custom/clock"],
  "modules-right": ["image#net", "image#vol", "image#pwr"],
  "custom/ws-active": {
    "exec": "printf ' \\n'",
    "interval": "once",
    "tooltip": false
  },
  "custom/ws-inactive": {
    "exec": "printf ' \\n'",
    "interval": "once",
    "tooltip": false
  },
  "custom/clock": {
    "exec": "printf 'Dec 26  9:15 PM\\n'",
    "interval": "once",
    "tooltip": false
  },
  "image#net": {
    "path": "${WAYBAR_ICONS}/net.svg",
    "size": 14,
    "tooltip": false
  },
  "image#vol": {
    "path": "${WAYBAR_ICONS}/vol.svg",
    "size": 14,
    "tooltip": false
  },
  "image#pwr": {
    "path": "${WAYBAR_ICONS}/pwr.svg",
    "size": 14,
    "tooltip": false
  }
}
EOF

  cat > "$WAYBAR_CSS" <<'EOF'
* {
  border: none;
  border-radius: 0;
  font-family: "Ubuntu Sans", "Ubuntu", "DejaVu Sans", sans-serif;
  font-size: 12px;
  font-weight: 500;
  min-height: 0;
}
window#waybar {
  background: #1d1d1d;
  color: #f2f2f2;
}
#custom-ws-active {
  background: #f2f2f2;
  border-radius: 99px;
  font-size: 1px;
  min-width: 22px;
  min-height: 6px;
  margin: 10px 4px 10px 14px;
  padding: 0;
}
#custom-ws-inactive {
  background: rgba(242, 242, 242, 0.45);
  border-radius: 99px;
  font-size: 1px;
  min-width: 6px;
  min-height: 6px;
  margin: 10px 0 10px 2px;
  padding: 0;
}
#custom-clock {
  color: #f2f2f2;
  font-weight: 600;
}
#image.net,
#image.vol,
#image.pwr {
  padding: 0 5px;
}
#image.pwr {
  margin-right: 10px;
}
EOF

  cat > "$SWAY_CFG" <<EOF
output HEADLESS-1 resolution 2720x1530 scale 2 bg ${BG_SPEC}
default_border none
default_floating_border none
focus_follows_mouse no
for_window [app_id="aftertalk"] floating enable, border none
for_window [app_id="org.gnome.Nautilus"] floating enable, border none
EOF
else
  cat > "$SWAY_CFG" <<'EOF'
# Zero window rules — fixed-size AfterTalk windows must auto-float via min==max hints.
output HEADLESS-1 resolution 1280x800 scale 1 bg #666699 solid_color
default_border none
default_floating_border none
focus_follows_mouse no
EOF
fi

SWAY_PID=""
WAYBAR_PID=""
APP_PID=""
NAUTILUS_PID=""
FUSE_PID=""
FUSE_MOUNT_DIR=""
DBUS_PID=""

cleanup() {
  if [[ -n "$NAUTILUS_PID" ]] && kill -0 "$NAUTILUS_PID" 2>/dev/null; then
    kill "$NAUTILUS_PID" 2>/dev/null || true
    wait "$NAUTILUS_PID" 2>/dev/null || true
  fi
  if [[ -n "$FUSE_MOUNT_DIR" ]]; then
    fusermount3 -u "$FUSE_MOUNT_DIR" 2>/dev/null || umount "$FUSE_MOUNT_DIR" 2>/dev/null || true
    rmdir "$FUSE_MOUNT_DIR" 2>/dev/null || true
  fi
  if [[ -n "$FUSE_PID" ]] && kill -0 "$FUSE_PID" 2>/dev/null; then
    kill "$FUSE_PID" 2>/dev/null || true
    wait "$FUSE_PID" 2>/dev/null || true
  fi
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  if [[ -n "$WAYBAR_PID" ]] && kill -0 "$WAYBAR_PID" 2>/dev/null; then
    kill "$WAYBAR_PID" 2>/dev/null || true
    wait "$WAYBAR_PID" 2>/dev/null || true
  fi
  if [[ -n "$DBUS_PID" ]] && kill -0 "$DBUS_PID" 2>/dev/null; then
    kill "$DBUS_PID" 2>/dev/null || true
    wait "$DBUS_PID" 2>/dev/null || true
  fi
  if [[ -n "$SWAY_PID" ]] && kill -0 "$SWAY_PID" 2>/dev/null; then
    kill "$SWAY_PID" 2>/dev/null || true
    wait "$SWAY_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR" 2>/dev/null || true
}
trap cleanup EXIT

echo "==> Starting headless Sway compositor..."
export XDG_RUNTIME_DIR="$RUNTIME_DIR"
export WLR_BACKENDS=headless
export WLR_LIBINPUT_NO_DEVICES=1
export WLR_RENDERER=pixman
export LIBGL_ALWAYS_SOFTWARE=1
export MESA_GL_VERSION_OVERRIDE=3.3

sway --unsupported-gpu -c "$SWAY_CFG" >"$SWAY_LOG" 2>&1 &
SWAY_PID=$!

WAYLAND_SOCK=""
SWAY_SOCK=""
for _ in $(seq 1 50); do
  if ! kill -0 "$SWAY_PID" 2>/dev/null; then
    echo "Error: Sway exited prematurely:" >&2
    cat "$SWAY_LOG" >&2
    exit 1
  fi
  WAYLAND_SOCK="$(find "$RUNTIME_DIR" -maxdepth 1 -name 'wayland-*' ! -name '*.lock' -print -quit 2>/dev/null || true)"
  SWAY_SOCK="$(find "$RUNTIME_DIR" -maxdepth 1 -name 'sway-ipc.*.sock' -print -quit 2>/dev/null || true)"
  if [[ -n "$WAYLAND_SOCK" && -n "$SWAY_SOCK" ]]; then
    break
  fi
  sleep 0.1
done

if [[ -z "$WAYLAND_SOCK" || -z "$SWAY_SOCK" ]]; then
  echo "Error: Timed out waiting for Sway sockets." >&2
  cat "$SWAY_LOG" >&2
  exit 1
fi

export WAYLAND_DISPLAY="$(basename "$WAYLAND_SOCK")"
export SWAYSOCK="$SWAY_SOCK"
echo "==> Sway ready (WAYLAND_DISPLAY=$WAYLAND_DISPLAY)"

  echo "==> Launching AfterTalkGUI natively on Wayland..."
if [[ "$HERO_MODE" == "1" ]]; then
  command -v nautilus >/dev/null 2>&1 || { echo "Error: nautilus not found for --hero mode" >&2; exit 1; }
  CLEAN_HOME="$WORK_DIR/home"
  STAGE_HD_DIR="$WORK_DIR/stage/Quadra 800 HD"
  mkdir -p \
    "$CLEAN_HOME/.config/gtk-4.0" \
    "$CLEAN_HOME/.config/gtk-3.0" \
    "$STAGE_HD_DIR/Apple Extras" \
    "$STAGE_HD_DIR/Applications" \
    "$STAGE_HD_DIR/System Folder" \
    "$STAGE_HD_DIR/Utilities"

  # Populate identical Mac OS 8.1 items with valid MIME magic bytes so GNOME Files
  # renders genuine native Yaru folder, text document, video, audio, and application icons.
  python3 - "$STAGE_HD_DIR" <<'PY'
import os, struct, sys

root = sys.argv[1]
# Plain text document -> Yaru text document icon
with open(os.path.join(root, "About Mac OS 8.1 Update"), "w", encoding="utf-8") as f:
    f.write("About Mac OS 8.1 Update\n\nWelcome to Mac OS 8.1 on Macintosh Quadra 800.\n")

# Minimal valid QuickTime movie header (ftypqt  ) -> Yaru video icon
ftyp = struct.pack(">I4s4sI4s", 20, b"ftyp", b"qt  ", 0x20050300, b"qt  ")
with open(os.path.join(root, "Apple Video Player"), "wb") as f:
    f.write(ftyp + struct.pack(">I4s", 8, b"moov"))

# Minimal valid AIFF audio header -> Yaru audio icon
aiff = struct.pack(">4sI4s", b"FORM", 4, b"AIFF")
with open(os.path.join(root, "AppleCD Audio Player"), "wb") as f:
    f.write(aiff)

# Minimal valid ELF executable header -> Yaru application/executable icon
elf_hdr = (
    b"\x7fELF\x02\x01\x01\x00" + b"\x00" * 8 +
    struct.pack("<HHIQQQIHHHHHH", 2, 62, 1, 0, 0, 0, 0, 64, 0, 0, 0, 0, 0)
)
p = os.path.join(root, "Drive Setup")
with open(p, "wb") as f:
    f.write(elf_hdr)
os.chmod(p, 0o755)
PY

  # Mount Quadra 800 HD via real kernel FUSE 3 (fuse.aftertalk) under /media/<user>/Quadra 800 HD
  # so GIO (GUnixVolumeMonitor) & Ubuntu Files (Nautilus) automatically display Quadra 800 HD
  # as a mounted volume in the sidebar (with drive icon & eject button) and root the path bar
  # directly at [drive icon] Quadra 800 HD with zero clipped "Home /".
  MAC_HD_DIR="$STAGE_HD_DIR"
  if [[ -c /dev/fuse ]] && pkg-config --exists fuse3 && command -v clang >/dev/null 2>&1; then
    FUSE_HELPER="$WORK_DIR/fuse_stage"
    cat > "$WORK_DIR/fuse_stage.c" <<'FUSEC'
#define FUSE_USE_VERSION 31
#include <fuse3/fuse.h>
#include <string.h>
#include <errno.h>
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>
#include <fcntl.h>
#include <stdio.h>

static const char *src_root = NULL;
static void fullpath(char *buf, size_t n, const char *path) {
    snprintf(buf, n, "%s%s", src_root, path);
}
static int fs_getattr(const char *path, struct stat *st, struct fuse_file_info *fi) {
    (void)fi;
    char p[1024]; fullpath(p, sizeof(p), path);
    return lstat(p, st) == -1 ? -errno : 0;
}
static int fs_readdir(const char *path, void *buf, fuse_fill_dir_t filler, off_t off, struct fuse_file_info *fi, enum fuse_readdir_flags fl) {
    (void)off; (void)fi; (void)fl;
    char p[1024]; fullpath(p, sizeof(p), path);
    DIR *dp = opendir(p);
    if (!dp) return -errno;
    struct dirent *de;
    while ((de = readdir(dp)) != NULL) {
        struct stat st; memset(&st, 0, sizeof(st));
        st.st_ino = de->d_ino; st.st_mode = de->d_type << 12;
        if (filler(buf, de->d_name, &st, 0, 0)) break;
    }
    closedir(dp);
    return 0;
}
static int fs_open(const char *path, struct fuse_file_info *fi) {
    char p[1024]; fullpath(p, sizeof(p), path);
    int fd = open(p, O_RDONLY);
    if (fd == -1) return -errno;
    close(fd);
    return 0;
}
static int fs_read(const char *path, char *buf, size_t size, off_t offset, struct fuse_file_info *fi) {
    (void)fi;
    char p[1024]; fullpath(p, sizeof(p), path);
    int fd = open(p, O_RDONLY);
    if (fd == -1) return -errno;
    ssize_t res = pread(fd, buf, size, offset);
    int err = errno;
    close(fd);
    return res == -1 ? -err : (int)res;
}
static const struct fuse_operations ops = {
    .getattr = fs_getattr, .readdir = fs_readdir, .open = fs_open, .read = fs_read,
};
int main(int argc, char *argv[]) {
    if (argc < 3) return 1;
    src_root = argv[1];
    char *fargv[16]; int fargc = 0;
    fargv[fargc++] = argv[0];
    for (int i = 2; i < argc && fargc < 15; i++) fargv[fargc++] = argv[i];
    return fuse_main(fargc, fargv, &ops, NULL);
}
FUSEC
    if clang "$WORK_DIR/fuse_stage.c" $(pkg-config --cflags --libs fuse3) -o "$FUSE_HELPER" 2>/dev/null; then
      MEDIA_MOUNT="/media/$(id -un)/Quadra 800 HD"
      mkdir -p "$MEDIA_MOUNT"
      "$FUSE_HELPER" "$STAGE_HD_DIR" -f -o ro,subtype=aftertalk,fsname=Quadra800 "$MEDIA_MOUNT" >"$WORK_DIR/fuse.log" 2>&1 &
      FUSE_PID=$!
      for _ in $(seq 1 30); do
        if grep -q "Quadra\\\\040800\\\\040HD" /proc/self/mountinfo 2>/dev/null; then
          FUSE_MOUNT_DIR="$MEDIA_MOUNT"
          MAC_HD_DIR="$MEDIA_MOUNT"
          echo "==> Mounted Quadra 800 HD via FUSE 3 (fuse.aftertalk) at $MEDIA_MOUNT"
          break
        fi
        sleep 0.1
      done
    fi
  fi

  # Configure authentic Ubuntu 24.04 Libadwaita Light or Dark appearance for Nautilus.
  # Important: NEVER set GTK_THEME for Libadwaita Nautilus 46 — legacy GTK4 stylesheets
  # (both Yaru and Adwaita:dark) inject `gridview > child box { margin: 12px; }`, which
  # creates a giant ~44px blank gap below every icon. Use Libadwaita's native color scheme
  # (`ADW_DEBUG_COLOR_SCHEME`) with the Yaru icon theme & Ubuntu Sans font instead.
  if [[ "$APPEARANCE" == "dark" ]]; then
    NAUTILUS_COLOR_SCHEME="prefer-dark"
    NAUTILUS_ADW_SCHEME="prefer-dark"
  else
    NAUTILUS_COLOR_SCHEME="prefer-light"
    NAUTILUS_ADW_SCHEME="prefer-light"
  fi
  cat > "$CLEAN_HOME/.config/gtk-4.0/settings.ini" <<EOF
[Settings]
gtk-icon-theme-name=Yaru
gtk-font-name=Ubuntu Sans 9.5
gtk-decoration-layout=:minimize,maximize,close
EOF
  cp "$CLEAN_HOME/.config/gtk-4.0/settings.ini" "$CLEAN_HOME/.config/gtk-3.0/settings.ini"
  # Compact headerbar button spacing ONLY (never touch gridview icon cells!) so the full
  # "[drive] PowerMac G4 HD" path bar and "PowerMac G4 HD [eject]" sidebar both fit unclipped at 673px.
  cat > "$CLEAN_HOME/.config/gtk-4.0/gtk.css" <<'CSS'
headerbar button { min-width: 22px; padding-left: 3px; padding-right: 3px; }
headerbar .linked > button { min-width: 22px; padding-left: 3px; padding-right: 3px; }
.nautilus-path-bar button { padding-left: 4px; padding-right: 4px; }
windowcontrols button { min-width: 20px; margin-left: 1px; margin-right: 1px; }
CSS

  # Allow real Nautilus 46 to size cleanly to the 673x320 top-right hero slot (matching
  # macOS Finder's exact 673x320 rect and 14px wallpaper gap above Quadra 800)
  # in desktop mode (sidebar + top headerbar, no overflowing mobile bottom bar) via GLib's
  # official G_RESOURCE_OVERLAYS mechanism.
  NAUTILUS_UI_OVERLAY="$WORK_DIR/nautilus-window.ui"
  python3 - "$NAUTILUS_UI_OVERLAY" <<'PY'
import sys
data = open("/usr/bin/nautilus", "rb").read()
idx = data.find(b'<template class="NautilusWindow"')
if idx != -1:
    start = data.rfind(b"<?xml", 0, idx)
    end = data.find(b"</interface>", idx) + 12
    xml = data[start:end].decode("utf-8")
    xml = xml.replace('<property name="height-request">380</property>', '<property name="height-request">300</property>', 1)
    xml = xml.replace('<property name="max-sidebar-width">240</property>', '<property name="min-sidebar-width">196</property>\n            <property name="max-sidebar-width">240</property>', 1)
    xml = xml.replace('<condition>max-width: 682sp</condition>', '<condition>max-width: 500sp</condition>', 1)
    open(sys.argv[1], "w", encoding="utf-8").write(xml)
PY

  # Start a private session D-Bus BEFORE launching Waybar or Nautilus so both connect cleanly
  DBUS_ADDR_FILE="$WORK_DIR/dbus.addr"
  DBUS_PID_FILE="$WORK_DIR/dbus.pid"
  dbus-daemon --session --fork --print-address=3 --print-pid=4 3>"$DBUS_ADDR_FILE" 4>"$DBUS_PID_FILE"
  export DBUS_SESSION_BUS_ADDRESS="$(cat "$DBUS_ADDR_FILE")"
  DBUS_PID="$(cat "$DBUS_PID_FILE")"

  # Launch Ubuntu-style GNOME dark top panel natively on Wayland via Waybar
  if command -v waybar >/dev/null 2>&1; then
    WAYBAR_LOG="$WORK_DIR/waybar.log"
    HOME="$CLEAN_HOME" GDK_BACKEND=wayland waybar -c "$WAYBAR_CFG" -s "$WAYBAR_CSS" >"$WAYBAR_LOG" 2>&1 &
    WAYBAR_PID=$!
    sleep 0.6
  fi

  # Use GLib keyfile backend so gsettings persists cleanly to $XDG_CONFIG_HOME without dconf-service
  mkdir -p "$CLEAN_HOME/.config/glib-2.0/settings"
  HOME="$CLEAN_HOME" XDG_CONFIG_HOME="$CLEAN_HOME/.config" GSETTINGS_BACKEND=keyfile \
    gsettings set org.gnome.desktop.interface color-scheme "$NAUTILUS_COLOR_SCHEME" || true
  HOME="$CLEAN_HOME" XDG_CONFIG_HOME="$CLEAN_HOME/.config" GSETTINGS_BACKEND=keyfile \
    gsettings set org.gnome.desktop.interface icon-theme 'Yaru' || true
  HOME="$CLEAN_HOME" XDG_CONFIG_HOME="$CLEAN_HOME/.config" GSETTINGS_BACKEND=keyfile \
    gsettings set org.gnome.desktop.interface font-name 'Ubuntu Sans 9.5' || true
  HOME="$CLEAN_HOME" XDG_CONFIG_HOME="$CLEAN_HOME/.config" GSETTINGS_BACKEND=keyfile \
    gsettings set org.gnome.desktop.wm.preferences button-layout ':minimize,maximize,close' || true
  HOME="$CLEAN_HOME" XDG_CONFIG_HOME="$CLEAN_HOME/.config" GSETTINGS_BACKEND=keyfile \
    gsettings set org.gnome.nautilus.preferences default-folder-viewer 'icon-view' || true
  HOME="$CLEAN_HOME" XDG_CONFIG_HOME="$CLEAN_HOME/.config" GSETTINGS_BACKEND=keyfile \
    gsettings set org.gnome.nautilus.preferences migrated-gtk-settings true || true
  HOME="$CLEAN_HOME" XDG_CONFIG_HOME="$CLEAN_HOME/.config" GSETTINGS_BACKEND=keyfile \
    gsettings set org.gnome.nautilus.icon-view default-zoom-level 'small' || true
  HOME="$CLEAN_HOME" XDG_CONFIG_HOME="$CLEAN_HOME/.config" GSETTINGS_BACKEND=keyfile \
    gsettings set org.gnome.nautilus.window-state initial-size '(673, 320)' || true
  HOME="$CLEAN_HOME" XDG_CONFIG_HOME="$CLEAN_HOME/.config" GSETTINGS_BACKEND=keyfile \
    gsettings set org.gtk.Settings.FileChooser sort-directories-first true || true
  HOME="$CLEAN_HOME" XDG_CONFIG_HOME="$CLEAN_HOME/.config" GSETTINGS_BACKEND=keyfile \
    gsettings set org.gtk.gtk4.Settings.FileChooser sort-directories-first true || true

  HOME="$CLEAN_HOME" \
  SDL_VIDEODRIVER=wayland \
  LIBGL_ALWAYS_SOFTWARE=1 \
  AFTERTALK_NO_TELEMETRY=1 \
  AFTERTALK_WAYLAND_HERO=1 \
  AFTERTALK_FORCE_ACTIVE=1 \
  AFTERTALK_APPEARANCE="$APPEARANCE" \
    "$GUI_BIN" >"$APP_LOG" 2>&1 &
  APP_PID=$!

  echo "==> Launching real GNOME Files (Nautilus) natively on Wayland..."
  NAUTILUS_LOG="$WORK_DIR/nautilus.log"
  NAUTILUS_ENV=(
    HOME="$CLEAN_HOME"
    XDG_CONFIG_HOME="$CLEAN_HOME/.config"
    GSETTINGS_BACKEND=keyfile
    GDK_BACKEND=wayland
    ADW_DEBUG_COLOR_SCHEME="$NAUTILUS_ADW_SCHEME"
    GSK_RENDERER=cairo
    LIBGL_ALWAYS_SOFTWARE=1
  )
  if [[ -f "$NAUTILUS_UI_OVERLAY" ]]; then
    NAUTILUS_ENV+=(G_RESOURCE_OVERLAYS="/org/gnome/nautilus/ui/nautilus-window.ui=${NAUTILUS_UI_OVERLAY}")
  fi
  env "${NAUTILUS_ENV[@]}" \
    nautilus --new-window "$MAC_HD_DIR" >"$NAUTILUS_LOG" 2>&1 &
  NAUTILUS_PID=$!
else
  SDL_VIDEODRIVER=wayland \
  LIBGL_ALWAYS_SOFTWARE=1 \
  AFTERTALK_WAYLAND_DEMO=1 \
  AFTERTALK_WAYLAND_DEMO_POPUP=1 \
    "$GUI_BIN" >"$APP_LOG" 2>&1 &
  APP_PID=$!
fi

# Wait until all expected xdg_shell windows appear in Sway's tree
TREE_JSON="$WORK_DIR/tree.json"
READY=0
for _ in $(seq 1 80); do
  if ! kill -0 "$APP_PID" 2>/dev/null; then
    echo "Error: AfterTalkGUI exited unexpectedly:" >&2
    cat "$APP_LOG" >&2
    exit 1
  fi
  if swaymsg -t get_tree >"$TREE_JSON" 2>/dev/null; then
    if python3 - "$TREE_JSON" "$HERO_MODE" <<'PY'
import json, sys
tree = json.load(open(sys.argv[1]))
hero = sys.argv[2] == "1"
aftertalk_names = set()
nautilus_names = set()
def walk(n):
    aid = n.get("app_id")
    nm = n.get("name")
    if aid == "aftertalk" and nm:
        aftertalk_names.add(nm)
    elif aid == "org.gnome.Nautilus" and nm:
        nautilus_names.add(nm)
    for k in ("nodes", "floating_nodes"):
        for c in n.get(k, []):
            walk(c)
walk(tree)
if hero:
    ok = (
        {"AfterTalk", "Peers Activity", "Quadra 800"}.issubset(aftertalk_names)
        and any("Quadra 800 HD" in nm for nm in nautilus_names)
    )
else:
    ok = {"Macintosh HD", "AfterTalk", "SimpleText Info"}.issubset(aftertalk_names)
sys.exit(0 if ok else 1)
PY
    then
      READY=1
      break
    fi
  fi
  sleep 0.25
done

if [[ "$READY" != "1" ]]; then
  echo "Error: Timed out waiting for hero windows in Sway." >&2
  echo "--- AfterTalkGUI log ---" >&2
  cat "$APP_LOG" >&2
  if [[ -f "${NAUTILUS_LOG:-}" ]]; then
    echo "--- Nautilus log ---" >&2
    cat "$NAUTILUS_LOG" >&2
  fi
  echo "--- Sway tree ---" >&2
  cat "$TREE_JSON" >&2 || true
  exit 1
fi

if [[ "$HERO_MODE" == "1" ]]; then
  # Arrange the 4 native Wayland windows into the exact 2x2 hero layout matching aftertalk-action.png:
  # Logical canvas is 1360x765 (2720x1530 at scale 2); y positions are below the 26px top bar.
  #   Left column  (x=14,  w=644): AfterTalk (y_ws=14, h=444), Peers Activity (y_ws=472, h=360)
  #   Right column (x=673, w=673): Nautilus Quadra 800 HD (y_ws=14, h=320), Quadra 800 (y_ws=348)
  sleep 1.0
  swaymsg '[app_id="aftertalk" title="^Peers Activity$"] resize set width 644 px height 360 px, move position 14 px 472 px' >/dev/null
  swaymsg '[app_id="org.gnome.Nautilus"] resize set width 673 px height 320 px, move position 673 px 14 px' >/dev/null
  swaymsg '[app_id="aftertalk" title="^Quadra 800$"] move position 673 px 348 px' >/dev/null
  swaymsg '[app_id="aftertalk" title="^AfterTalk$"] resize set width 644 px height 444 px, move position 14 px 14 px' >/dev/null

  # Set back-to-front stacking order and leave Ubuntu Files (Nautilus) actively focused
  # so the native file browser shows active headerbar & window chrome in a single live grim shot.
  swaymsg '[app_id="aftertalk" title="^Peers Activity$"] focus' >/dev/null
  sleep 0.15
  swaymsg '[app_id="aftertalk" title="^Quadra 800$"] focus' >/dev/null
  sleep 0.15
  swaymsg '[app_id="aftertalk" title="^AfterTalk$"] focus' >/dev/null
  sleep 0.15
  swaymsg '[app_id="org.gnome.Nautilus"] focus' >/dev/null
  sleep 0.8
  swaymsg -t get_tree >"$TREE_JSON"
  python3 - "$TREE_JSON" <<'PY'
import json, sys
tree = json.load(open(sys.argv[1]))
found = {}
def walk(node):
    aid = node.get("app_id")
    nm = node.get("name")
    if aid in ("aftertalk", "org.gnome.Nautilus") and nm:
        found[f"{aid}:{nm}"] = (node.get("shell"), node.get("rect"))
    for k in ("nodes", "floating_nodes"):
        for c in node.get(k, []):
            walk(c)
walk(tree)
for key in ("aftertalk:AfterTalk", "aftertalk:Peers Activity", "aftertalk:Quadra 800"):
    if key not in found:
        print(f"FAIL: Missing window {key!r} in Sway tree: {found}", file=sys.stderr)
        sys.exit(1)
    if found[key][0] != "xdg_shell":
        print(f"FAIL: Window {key!r} shell={found[key][0]!r}, expected xdg_shell", file=sys.stderr)
        sys.exit(1)
naut = [k for k in found if k.startswith("org.gnome.Nautilus:") and "Quadra 800 HD" in k]
if not naut:
    print(f"FAIL: Missing Nautilus Quadra 800 HD window in Sway tree: {found}", file=sys.stderr)
    sys.exit(1)
if found[naut[0]][0] != "xdg_shell":
    print(f"FAIL: Nautilus shell={found[naut[0]][0]!r}, expected xdg_shell", file=sys.stderr)
    sys.exit(1)
print("PASS: Native Wayland 4-window hero layout ready (all xdg_shell):", found)
PY
else
  # Allow the demo overflowing toolbar xdg_popup menu to open & render
  sleep 1.5

  # Refresh tree & verify Wayland driver + auto-floating semantics
  swaymsg -t get_tree >"$TREE_JSON"
  echo "==> Verifying Sway window tree & native Wayland driver..."
  python3 - "$TREE_JSON" "$APP_LOG" <<'PY'
import json, sys

tree = json.load(open(sys.argv[1]))
app_log = open(sys.argv[2]).read()

if "SDL3 active video driver: wayland" not in app_log:
    print("FAIL: Expected 'SDL3 active video driver: wayland' in AfterTalkGUI log.", file=sys.stderr)
    print(app_log, file=sys.stderr)
    sys.exit(1)

tiled = {}
floating = {}

def walk(node, is_floating=False):
    if node.get("app_id") == "aftertalk":
        info = {
            "name": node.get("name"),
            "shell": node.get("shell"),
            "type": node.get("type"),
            "rect": node.get("rect"),
        }
        if is_floating or node.get("type") == "floating_con":
            floating[node.get("name")] = info
        else:
            tiled[node.get("name")] = info
    for child in node.get("nodes", []):
        walk(child, is_floating)
    for child in node.get("floating_nodes", []):
        walk(child, True)

walk(tree)

print("Tiled windows:", json.dumps(tiled, indent=2))
print("Floating windows:", json.dumps(floating, indent=2))

errors = []
for name in ("SimpleText Info",):
    if name not in floating:
        errors.append(f"Fixed-size window '{name}' did not auto-float in Sway!")
    elif floating[name]["shell"] != "xdg_shell":
        errors.append(f"Window '{name}' shell is {floating[name]['shell']}, expected xdg_shell")

for name in ("Macintosh HD", "AfterTalk"):
    if name not in tiled:
        errors.append(f"Resizable window '{name}' was not found in tiled nodes!")
    elif tiled[name]["shell"] != "xdg_shell":
        errors.append(f"Window '{name}' shell is {tiled[name]['shell']}, expected xdg_shell")

if errors:
    for e in errors:
        print("FAIL:", e, file=sys.stderr)
    sys.exit(1)

print("PASS: Native Wayland xdg_shell multi-window & zero-config Sway auto-float verified!")
PY
fi

echo "==> Capturing live Sway compositor screenshot with grim..."
grim "$OUT_PATH"

if [[ "$HERO_MODE" == "1" ]]; then
  if [[ -z "$NAUTILUS_OUT_PATH" ]]; then
    NAUTILUS_OUT_PATH="$ROOT_DIR/website/public/gui/${APPEARANCE}/linux-nautilus-mounted.png"
  fi
  mkdir -p "$(dirname "$NAUTILUS_OUT_PATH")"

  NAUT_GEOM="$(python3 - "$TREE_JSON" <<'PY'
import json, sys
tree = json.load(open(sys.argv[1]))
rect = None
def walk(node):
    global rect
    if node.get("app_id") == "org.gnome.Nautilus" and "Quadra 800 HD" in (node.get("name") or ""):
        rect = node.get("rect")
        return
    for k in ("nodes", "floating_nodes"):
        for c in node.get(k, []):
            walk(c)
walk(tree)
if not rect:
    sys.exit(1)
print(f"{rect['x']},{rect['y']} {rect['width']}x{rect['height']}")
PY
)"
  echo "==> Capturing standalone Ubuntu Files (Nautilus) window (${NAUT_GEOM}) via two-background alpha matte..."
  swaymsg 'output HEADLESS-1 bg #000000 solid_color' >/dev/null
  sleep 0.3
  grim -g "$NAUT_GEOM" "$WORK_DIR/nautilus-black.png"
  swaymsg 'output HEADLESS-1 bg #ffffff solid_color' >/dev/null
  sleep 0.3
  grim -g "$NAUT_GEOM" "$WORK_DIR/nautilus-white.png"

  python3 - "$WORK_DIR/nautilus-black.png" "$WORK_DIR/nautilus-white.png" "$NAUTILUS_OUT_PATH" <<'PY'
import os, struct, sys, zlib

def read_png(path):
    with open(path, "rb") as f:
        data = f.read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", f"Not PNG: {path}"
    pos = 8
    idat = bytearray()
    w = h = bit_depth = color_type = None
    while pos < len(data):
        length, ctype = struct.unpack(">I4s", data[pos:pos+8])
        chunk = data[pos+8:pos+8+length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, bit_depth, color_type, comp, flt, interlace = struct.unpack(">IIBBBBB", chunk)
            assert bit_depth == 8 and comp == 0 and flt == 0 and interlace == 0
            assert color_type in (2, 6), f"Unsupported color_type {color_type}"
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    raw = zlib.decompress(bytes(idat))
    bpp = 3 if color_type == 2 else 4
    stride = w * bpp
    rows = []
    prev = bytearray(stride)
    idx = 0
    for _ in range(h):
        ftype = raw[idx]
        idx += 1
        cur = bytearray(raw[idx:idx+stride])
        idx += stride
        if ftype == 1:
            for i in range(bpp, stride):
                cur[i] = (cur[i] + cur[i - bpp]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                cur[i] = (cur[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                cur[i] = (cur[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                a = cur[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                cur[i] = (cur[i] + pr) & 0xFF
        elif ftype != 0:
            raise ValueError(f"Unknown PNG filter {ftype}")
        rows.append(cur)
        prev = cur
    return w, h, bpp, rows

def write_rgba_png(path, w, h, rows):
    def chunk(ctype, payload):
        crc = zlib.crc32(ctype + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + ctype + payload + struct.pack(">I", crc)
    raw = bytearray()
    for row in rows:
        raw.append(1)  # Sub filter
        raw.extend(row[:4])
        for i in range(4, len(row)):
            raw.append((row[i] - row[i - 4]) & 0xFF)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(bytes(raw), 9))
        + chunk(b"IEND", b"")
    )
    with open(path, "wb") as f:
        f.write(png)

wb, hb, bppb, rows_b = read_png(sys.argv[1])
ww, hw, bppw, rows_w = read_png(sys.argv[2])
assert (wb, hb) == (ww, hw), f"Mismatched dimensions: {(wb, hb)} vs {(ww, hw)}"

out_rows = []
for y in range(hb):
    rb = rows_b[y]
    rw = rows_w[y]
    out = bytearray(wb * 4)
    for x in range(wb):
        ib = x * bppb
        iw = x * bppw
        io = x * 4
        br, bg, bb = rb[ib], rb[ib+1], rb[ib+2]
        wr, wg, wb_c = rw[iw], rw[iw+1], rw[iw+2]
        diff = ((wr - br) + (wg - bg) + (wb_c - bb)) / 3.0
        alpha = 1.0 - diff / 255.0
        if alpha <= 0.002:
            continue
        elif alpha >= 0.998:
            out[io] = br
            out[io+1] = bg
            out[io+2] = bb
            out[io+3] = 255
        else:
            out[io] = min(255, int(round(br / alpha)))
            out[io+1] = min(255, int(round(bg / alpha)))
            out[io+2] = min(255, int(round(bb / alpha)))
            out[io+3] = max(1, min(254, int(round(alpha * 255.0))))
    out_rows.append(out)

assert out_rows[0][3] < 128, f"Expected translucent/transparent top-left corner, got alpha={out_rows[0][3]}"
assert out_rows[hb // 2][(wb // 2) * 4 + 3] == 255, "Expected opaque center pixel"
# Trim any clipped outer GTK4 CSD shadow pixels outside the rounded corners (pure black shadow
# composited over black has Br=Bg=Bb=0, whereas the actual Nautilus window border is >= 45).
for cy in range(36):
    for ry in (cy, hb - 1 - cy):
        row_o = out_rows[ry]
        rb = rows_b[ry]
        for cx in range(36):
            for rx in (cx, wb - 1 - cx):
                io = rx * 4
                ib = rx * bppb
                if row_o[io + 3] < 255 and rb[ib] <= 6 and rb[ib + 1] <= 6 and rb[ib + 2] <= 6:
                    row_o[io] = row_o[io + 1] = row_o[io + 2] = row_o[io + 3] = 0
assert out_rows[0][3] == 0, f"Expected clean transparent top-left corner after shadow trim, got alpha={out_rows[0][3]}"
write_rgba_png(sys.argv[3], wb, hb, out_rows)
size = os.path.getsize(sys.argv[3])
assert size > 10_000 and wb >= 1000 and hb >= 500
print(f"PASS: Captured standalone Nautilus window {sys.argv[3]} ({wb}x{hb}, {size} bytes)")
PY
fi

python3 - "$OUT_PATH" <<'PY'
import os, struct, sys, zlib
path = sys.argv[1]
size = os.path.getsize(path)
with open(path, "rb") as f:
    sig = f.read(8)
    assert sig == b"\x89PNG\r\n\x1a\n", f"Not a valid PNG: {path}"
    _, ihdr = struct.unpack(">I4s", f.read(8))
    assert ihdr == b"IHDR"
    w, h = struct.unpack(">II", f.read(8))
assert size > 10_000, f"Screenshot unexpectedly small ({size} bytes)"
assert w >= 1000 and h >= 600, f"Unexpected dimensions: {w}x{h}"
print(f"PASS: Captured live Wayland screenshot {path} ({w}x{h}, {size} bytes)")
PY
