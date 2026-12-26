#!/usr/bin/env bash
#
# capture-readme-screenshots.sh — Reproducible README & UI QA screenshot helper for AfterTalkGUI.
#
# Modes:
#   qa      Capture the full deterministic ~25-window Platinum UI QA suite (no VM required).
#   macos   Capture live AfterTalkGUI windows connected to a Classic Mac QEMU VM (vmenet0)
#           and composite them alongside the QEMU window into docs/screenshots/aftertalk-action.png.
#   linux   Run on a Linux X11 desktop (e.g. XFCE4 + nested QEMU over tap0/AF_PACKET), wait for
#           AfterTalkGUI's live desktop layout, and capture docs/screenshots/aftertalk-linux.png.
#
# Environment variables (for macos / linux live modes):
#   AFTERTALK_LIVE_SERVER     AFP server NBP name (default: "Quadra 800")
#   AFTERTALK_LIVE_USER       AFP username (default: "eric")
#   AFTERTALK_LIVE_PASSWORD   AFP password (required for live modes unless guest)
#   AFTERTALK_LIVE_VOLUME     AFP volume name (default: "Macintosh HD")
#   QEMU_ROM                  Optional: path to Quadra 800 ROM (starts qemu-system-m68k automatically)
#   QEMU_DISK                 Optional: path to Mac OS 8.1 disk image (requires QEMU_ROM)
#   QEMU_PRAM                 Optional: path to PRAM image (defaults to /tmp/aftertalk-pram.img)
#   QEMU_BOOT_WAIT            Seconds to wait after booting QEMU (default: 45)
#   OUT_DIR                   Scratch directory for individual window PNGs (default: /tmp/aftertalk-shots)
#   OUTPUT_IMAGE              Final output image path (defaults to docs/screenshots/aftertalk-*.png)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:-help}"
OUT_DIR="${OUT_DIR:-/tmp/aftertalk-shots}"

usage() {
  sed -n '3,22p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

case "$MODE" in
  -h|--help|help)
    usage
    ;;
  qa|macos|linux)
    ;;
  *)
    echo "Unknown mode: $MODE" >&2
    usage
    ;;
esac

mkdir -p "$OUT_DIR"

build_gui() {
  echo "==> Building AfterTalkGUI..."
  (cd "$REPO_ROOT" && swift build --product AfterTalkGUI > "$OUT_DIR/build.log" 2>&1) || {
    echo "Build failed. Tail of $OUT_DIR/build.log:" >&2
    tail -n 40 "$OUT_DIR/build.log" >&2
    exit 1
  }
}

QEMU_PID=""
cleanup() {
  if [[ -n "$QEMU_PID" ]]; then
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

maybe_start_qemu() {
  if [[ -z "${QEMU_ROM:-}" || -z "${QEMU_DISK:-}" ]]; then
    return 0
  fi
  command -v qemu-system-m68k >/dev/null 2>&1 || {
    echo "qemu-system-m68k not found in PATH" >&2
    exit 1
  }
  local pram="${QEMU_PRAM:-/tmp/aftertalk-pram.img}"
  [[ -f "$pram" ]] || dd if=/dev/zero of="$pram" bs=256 count=1 status=none

  local net_args=()
  if [[ "$(uname -s)" == "Darwin" ]]; then
    net_args=(-netdev vmnet-shared,id=net0 -device dp83932,netdev=net0)
  else
    net_args=(-netdev tap,id=net0,ifname="${QEMU_TAP:-tap0}",script=no,downscript=no -device dp83932,netdev=net0)
  fi

  echo "==> Booting Quadra 800 under qemu-system-m68k..."
  QEMU_AUDIO_DRV=none qemu-system-m68k \
    -M q800,audiodev=audio0 -audiodev none,id=audio0 -m 128 \
    -bios "$QEMU_ROM" \
    -g 800x600x8 \
    -drive "file=$pram,format=raw,if=mtd" \
    -device scsi-hd,scsi-id=0,drive=hd0 \
    -drive "file=$QEMU_DISK,media=disk,format=raw,if=none,id=hd0" \
    "${net_args[@]}" \
    > "$OUT_DIR/qemu.log" 2>&1 &
  QEMU_PID=$!

  local wait_sec="${QEMU_BOOT_WAIT:-45}"
  echo "==> Waiting ${wait_sec}s for Mac OS to boot and start File Sharing..."
  sleep "$wait_sec"
}

if [[ "$MODE" == "qa" ]]; then
  build_gui
  echo "==> Capturing Platinum UI QA suite into $OUT_DIR..."
  AFTERTALK_CAPTURE_DIR="$OUT_DIR" "$REPO_ROOT/.build/debug/AfterTalkGUI" > "$OUT_DIR/gui.log" 2>&1
  echo "==> Done! Captured $(ls -1 "$OUT_DIR"/*.png 2>/dev/null | wc -l | tr -d ' ') screenshots in $OUT_DIR"
  exit 0
fi

if [[ "$MODE" == "macos" ]]; then
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "macos mode must be run on macOS." >&2
    exit 1
  fi
  build_gui
  maybe_start_qemu

  OUTPUT_IMAGE="${OUTPUT_IMAGE:-$REPO_ROOT/docs/screenshots/aftertalk-action.png}"
  echo "==> Running live hero capture against '${AFTERTALK_LIVE_SERVER:-Quadra 800}'..."
  AFTERTALK_CAPTURE_DIR="$OUT_DIR" \
  AFTERTALK_LIVE_HERO=1 \
  AFTERTALK_LIVE_SERVER="${AFTERTALK_LIVE_SERVER:-Quadra 800}" \
  AFTERTALK_LIVE_USER="${AFTERTALK_LIVE_USER:-eric}" \
  AFTERTALK_LIVE_PASSWORD="${AFTERTALK_LIVE_PASSWORD:-}" \
  AFTERTALK_LIVE_VOLUME="${AFTERTALK_LIVE_VOLUME:-Macintosh HD}" \
    "$REPO_ROOT/.build/debug/AfterTalkGUI" > "$OUT_DIR/gui.log" 2>&1

  echo "==> Captured live AfterTalk windows in $OUT_DIR:"
  ls -lh "$OUT_DIR"/live-*.png

  # Optionally capture QEMU window via CoreGraphics / screencapture and composite if Pillow is installed
  if command -v python3 >/dev/null 2>&1 && python3 -c "import PIL" 2>/dev/null; then
    QEMU_WIN_ID=$(osascript -e 'tell application "System Events" to get id of first window of (first process whose name contains "qemu")' 2>/dev/null || true)
    if [[ -n "$QEMU_WIN_ID" ]]; then
      screencapture -l "$QEMU_WIN_ID" -o "$OUT_DIR/live-qemu.png" || true
    fi
    if [[ -f "$OUT_DIR/live-qemu.png" && -f "$OUT_DIR/live-finder.png" && -f "$OUT_DIR/live-chooser.png" ]]; then
      python3 - "$OUT_DIR" "$OUTPUT_IMAGE" <<'PY'
import sys, os
from PIL import Image

out_dir, dest = sys.argv[1], sys.argv[2]
W, H = 2640, 1580
canvas = Image.new("RGBA", (W, H), (102, 102, 153, 255))  # Classic Mac OS 9 Lavender

def paste(name, x, y):
    path = os.path.join(out_dir, name)
    if os.path.exists(path):
        im = Image.open(path).convert("RGBA")
        canvas.alpha_composite(im, (x, y))

paste("live-qemu.png", 48, 48)
paste("live-toolbar.png", 48, 1340)
paste("live-finder.png", 1710, 48)
paste("live-chooser.png", 1500, 790)
paste("live-getinfo.png", 860, 820)

os.makedirs(os.path.dirname(dest), exist_ok=True)
canvas.convert("RGB").save(dest, "PNG", optimize=True)
print(f"==> Wrote composite hero screenshot: {dest}")
PY
    else
      echo "Note: live-qemu.png not captured automatically (QEMU window not found). Individual window PNGs are in $OUT_DIR."
    fi
  else
    echo "Note: Install Pillow (python3 -m pip install pillow) to auto-composite $OUTPUT_IMAGE. Window PNGs are in $OUT_DIR."
  fi
  exit 0
fi

if [[ "$MODE" == "linux" ]]; then
  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "linux mode must be run inside a Linux X11 session (e.g. XFCE4)." >&2
    exit 1
  fi
  command -v scrot >/dev/null 2>&1 || {
    echo "scrot is required for Linux desktop capture (apt-get install scrot)." >&2
    exit 1
  }
  build_gui
  maybe_start_qemu

  OUTPUT_IMAGE="${OUTPUT_IMAGE:-$REPO_ROOT/docs/screenshots/aftertalk-linux.png}"
  READY_FILE="$OUT_DIR/live-ready.txt"
  rm -f "$READY_FILE"

  echo "==> Launching AfterTalkGUI in live desktop layout mode..."
  AFTERTALK_CAPTURE_DIR="$OUT_DIR" \
  AFTERTALK_LIVE_HERO=1 \
  AFTERTALK_LIVE_DESKTOP=1 \
  AFTERTALK_LIVE_SERVER="${AFTERTALK_LIVE_SERVER:-Quadra 800}" \
  AFTERTALK_LIVE_USER="${AFTERTALK_LIVE_USER:-eric}" \
  AFTERTALK_LIVE_PASSWORD="${AFTERTALK_LIVE_PASSWORD:-}" \
  AFTERTALK_LIVE_VOLUME="${AFTERTALK_LIVE_VOLUME:-Macintosh HD}" \
    "$REPO_ROOT/.build/debug/AfterTalkGUI" > "$OUT_DIR/gui.log" 2>&1 &
  GUI_PID=$!

  echo "==> Waiting for $READY_FILE..."
  for _ in $(seq 1 90); do
    if [[ -f "$READY_FILE" ]]; then
      break
    fi
    sleep 1
  done

  if [[ ! -f "$READY_FILE" ]]; then
    echo "Timed out waiting for AfterTalkGUI live desktop layout. Log:" >&2
    tail -n 30 "$OUT_DIR/gui.log" >&2
    kill "$GUI_PID" 2>/dev/null || true
    exit 1
  fi

  sleep 1
  mkdir -p "$(dirname "$OUTPUT_IMAGE")"
  scrot -o "$OUTPUT_IMAGE"
  kill "$GUI_PID" 2>/dev/null || true
  wait "$GUI_PID" 2>/dev/null || true
  echo "==> Wrote Linux README screenshot: $OUTPUT_IMAGE"
fi
