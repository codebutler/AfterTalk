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
#   --hero                Capture the 5-window README/website hero layout matching
#                         docs/screenshots/aftertalk-action.png (2720x1530 HiDPI)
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
HERO_MODE=0
APPEARANCE="light"
SKIP_BUILD=0
USE_DOCKER=0
SDL3_VERSION="${SDL3_VERSION:-3.2.8}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)
      OUT_PATH="$2"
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

  echo "==> Running headless Wayland (Sway) verification in Docker (swift:6.4.4-noble)..."
  docker run --rm \
    -v "$ROOT_DIR":/src \
    -v "$OUT_DIR":/out \
    -v aftertalk-wayland-build:/src/.build \
    -v aftertalk-wayland-sdl3:/opt/sdl3-cache \
    -w /src \
    -e SDL3_VERSION="$SDL3_VERSION" \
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
        libdbus-1-dev libfuse3-dev libpng-dev >/dev/null

      if [[ ! -f /opt/sdl3-cache/lib/pkgconfig/sdl3.pc ]]; then
        echo '==> Building SDL ${SDL3_VERSION} into cached volume...'
        curl -fsSL https://github.com/libsdl-org/SDL/releases/download/release-${SDL3_VERSION}/SDL3-${SDL3_VERSION}.tar.gz \
          | tar -xz -C /tmp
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
    "
  echo "==> Live Wayland screenshot saved to: $OUT_ABS"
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
    swift test --filter SwiftImGuiTests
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
    BG_COLOR="#1b2435"
    BAR_BG="#151b28"
    BAR_FG="#e4e8f0"
    BAR_WS_BG="#33415a"
    BAR_WS_FG="#ffffff"
  else
    BG_COLOR="#7d98b8"
    BAR_BG="#e8ebf0"
    BAR_FG="#1e222a"
    BAR_WS_BG="#637a99"
    BAR_WS_FG="#ffffff"
  fi
  STATUS_SH="$WORK_DIR/status.sh"
  cat > "$STATUS_SH" <<'STATUSEOF'
#!/bin/sh
while true; do
  printf 'AfterTalk · Native Wayland (Sway)   Sat Dec 26  9:15 PM\n'
  sleep 60
done
STATUSEOF
  chmod +x "$STATUS_SH"
  cat > "$SWAY_CFG" <<EOF
output HEADLESS-1 resolution 2720x1530 scale 2 bg ${BG_COLOR} solid_color
default_border none
default_floating_border none
focus_follows_mouse no
for_window [app_id="aftertalk"] floating enable, border none
bar {
    position top
    height 26
    font pango:DejaVu Sans 10
    status_command ${STATUS_SH}
    colors {
        background ${BAR_BG}
        statusline ${BAR_FG}
        focused_workspace ${BAR_WS_BG} ${BAR_WS_BG} ${BAR_WS_FG}
    }
}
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
APP_PID=""

cleanup() {
  if [[ -n "$APP_PID" ]] && kill -0 "$APP_PID" 2>/dev/null; then
    kill "$APP_PID" 2>/dev/null || true
    wait "$APP_PID" 2>/dev/null || true
  fi
  if [[ -n "$SWAY_PID" ]] && kill -0 "$SWAY_PID" 2>/dev/null; then
    kill "$SWAY_PID" 2>/dev/null || true
    wait "$SWAY_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK_DIR"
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
  CLEAN_HOME="$WORK_DIR/home"
  mkdir -p "$CLEAN_HOME"
  HOME="$CLEAN_HOME" \
  SDL_VIDEODRIVER=wayland \
  LIBGL_ALWAYS_SOFTWARE=1 \
  AFTERTALK_NO_TELEMETRY=1 \
  AFTERTALK_WAYLAND_HERO=1 \
  AFTERTALK_APPEARANCE="$APPEARANCE" \
    "$GUI_BIN" >"$APP_LOG" 2>&1 &
  APP_PID=$!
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
names = set()
def walk(n):
    if n.get("app_id") == "aftertalk" and n.get("name"):
        names.add(n["name"])
    for k in ("nodes", "floating_nodes"):
        for c in n.get(k, []):
            walk(c)
walk(tree)
required = (
    {"AfterTalk", "Peers Activity", "Macintosh HD", "Disk Copy Info", "PowerMac G4 — Control"}
    if hero
    else {"Macintosh HD", "AfterTalk", "SimpleText Info"}
)
sys.exit(0 if required.issubset(names) else 1)
PY
    then
      READY=1
      break
    fi
  fi
  sleep 0.25
done

if [[ "$READY" != "1" ]]; then
  echo "Error: Timed out waiting for AfterTalkGUI windows in Sway." >&2
  echo "--- AfterTalkGUI log ---" >&2
  cat "$APP_LOG" >&2
  echo "--- Sway tree ---" >&2
  cat "$TREE_JSON" >&2 || true
  exit 1
fi

if [[ "$HERO_MODE" == "1" ]]; then
  # Arrange the 5 native Wayland windows into the exact hero layout matching aftertalk-action.png
  # Logical canvas is 1360x765 (2720x1530 at scale 2); positions are below the 26px top bar.
  sleep 0.8
  swaymsg '[app_id="aftertalk" title="^Peers Activity$"] resize set width 684 px height 278 px, move position 16 px 476 px' >/dev/null
  swaymsg '[app_id="aftertalk" title="^Macintosh HD$"] resize set width 476 px height 344 px, move position 722 px 16 px' >/dev/null
  swaymsg '[app_id="aftertalk" title="^Disk Copy Info$"] move position 980 px 218 px' >/dev/null
  swaymsg '[app_id="aftertalk" title="^PowerMac G4 — Control$"] move position 674 px 370 px' >/dev/null
  swaymsg '[app_id="aftertalk" title="^AfterTalk$"] resize set width 640 px height 444 px, move position 16 px 16 px' >/dev/null

  # Set back-to-front stacking order: Peers Activity -> Macintosh HD -> Disk Copy Info -> PowerMac G4 — Control -> AfterTalk
  for win_title in "^Peers Activity$" "^Macintosh HD$" "^Disk Copy Info$" "^PowerMac G4 — Control$" "^AfterTalk$"; do
    swaymsg "[app_id=\"aftertalk\" title=\"${win_title}\"] focus" >/dev/null
    sleep 0.15
  done
  sleep 0.8
  swaymsg -t get_tree >"$TREE_JSON"
  python3 - "$TREE_JSON" <<'PY'
import json, sys
tree = json.load(open(sys.argv[1]))
found = {}
def walk(node):
    if node.get("app_id") == "aftertalk" and node.get("name"):
        found[node["name"]] = (node.get("shell"), node.get("rect"))
    for k in ("nodes", "floating_nodes"):
        for c in node.get(k, []):
            walk(c)
walk(tree)
required = ("AfterTalk", "Peers Activity", "Macintosh HD", "Disk Copy Info", "PowerMac G4 — Control")
for name in required:
    if name not in found:
        print(f"FAIL: Missing window {name!r} in Sway tree: {found}", file=sys.stderr)
        sys.exit(1)
    if found[name][0] != "xdg_shell":
        print(f"FAIL: Window {name!r} shell={found[name][0]!r}, expected xdg_shell", file=sys.stderr)
        sys.exit(1)
print("PASS: Native Wayland 5-window hero layout ready (all xdg_shell):", found)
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
