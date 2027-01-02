#!/usr/bin/env bash
#
# capture-readme-screenshots.sh — Reproducible README & UI QA screenshot helper for AfterTalkGUI.
#
# Modes:
#   qa      Capture the full deterministic ~25-window Platinum UI QA suite (no VM required).
#   macos   Capture live AfterTalkGUI windows connected to a running Classic Mac VM
#           (Shared Network / vmenet0) for compositing real AfterTalkGUI Platinum windows
#           (Remote Control viewing a genuine Classic Mac desktop, Finder, Chooser, Floating
#           Toolbar, and Get Info — never synthesized third-party app chrome) into
#           docs/screenshots/aftertalk-action.png (and aftertalk-action-dark.png for --dark).
#   linux   Capture AfterTalkGUI on a modern native Wayland desktop (Sway + grim,
#           SDL_VIDEODRIVER=wayland — never X11/XWayland/XFCE) into
#           docs/screenshots/aftertalk-linux.png (see also ./scripts/test-wayland-headless.sh).
#
# Environment variables (for macos / linux live modes):
#   AFTERTALK_LIVE_SERVER     AFP server NBP name (default: "Quadra 800")
#   AFTERTALK_LIVE_USER       AFP username (default: "eric")
#   AFTERTALK_LIVE_PASSWORD   AFP password (required for live modes unless guest)
#   AFTERTALK_LIVE_VOLUME     AFP volume name (default: "Macintosh HD")
#   UTM_VM                    macOS: Optional UTM VM name or UUID (e.g. "Mac OS 8.1") to boot
#                             via utmctl if stopped so AfterTalkGUI can connect live.
#   UTMCTL                    macOS: Path to utmctl (default: PATH or UTM.app/Contents/MacOS/utmctl)
#   UTM_STOP_ON_EXIT          macOS: Set to 1 to stop UTM_VM on exit if this script started it (default: 0)
#   VM_BOOT_WAIT              Seconds to wait after starting a VM (default: 30)
#   OUT_DIR                   Scratch directory for individual window PNGs (default: /tmp/aftertalk-shots)
#   OUTPUT_IMAGE              Final output image path (defaults to docs/screenshots/aftertalk-*.png)

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:-help}"
OUT_DIR="${OUT_DIR:-/tmp/aftertalk-shots}"

usage() {
  sed -n '3,28p' "$0" | sed 's/^# \{0,1\}//'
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
STARTED_UTM_VM=""
RESOLVED_UTMCTL=""

resolve_utmctl() {
  if [[ -n "${UTMCTL:-}" ]]; then
    echo "$UTMCTL"
  elif command -v utmctl >/dev/null 2>&1; then
    command -v utmctl
  elif [[ -x "/Applications/UTM.app/Contents/MacOS/utmctl" ]]; then
    echo "/Applications/UTM.app/Contents/MacOS/utmctl"
  else
    echo ""
  fi
}

cleanup() {
  if [[ -n "$QEMU_PID" ]]; then
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  if [[ -n "$STARTED_UTM_VM" && "${UTM_STOP_ON_EXIT:-0}" == "1" && -n "$RESOLVED_UTMCTL" ]]; then
    echo "==> Stopping UTM VM '$STARTED_UTM_VM'..."
    "$RESOLVED_UTMCTL" stop "$STARTED_UTM_VM" 2>/dev/null || true
  fi
}
trap cleanup EXIT

maybe_start_utm() {
  if [[ -z "${UTM_VM:-}" ]]; then
    return 0
  fi
  RESOLVED_UTMCTL="$(resolve_utmctl)"
  if [[ -z "$RESOLVED_UTMCTL" ]]; then
    echo "utmctl not found (install UTM.app or set UTMCTL)" >&2
    exit 1
  fi
  local status
  status="$("$RESOLVED_UTMCTL" status "$UTM_VM" 2>/dev/null | tr -d '\r' | awk '{print $NF}')" || {
    echo "UTM VM '$UTM_VM' not found. Available VMs:" >&2
    "$RESOLVED_UTMCTL" list >&2 || true
    exit 1
  }
  if [[ "$status" == "started" ]]; then
    echo "==> UTM VM '$UTM_VM' is already running."
    return 0
  fi
  echo "==> Starting UTM VM '$UTM_VM'..."
  "$RESOLVED_UTMCTL" start "$UTM_VM"
  STARTED_UTM_VM="$UTM_VM"

  local wait_sec="${VM_BOOT_WAIT:-${QEMU_BOOT_WAIT:-30}}"
  echo "==> Waiting ${wait_sec}s for Classic Mac OS to boot and start File Sharing..."
  sleep "$wait_sec"
}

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
    net_args=(-netdev vmnet-shared,id=net0 -net nic,model=dp83932,netdev=net0)
  else
    net_args=(-netdev tap,id=net0,ifname="${QEMU_TAP:-tap0}",script=no,downscript=no -net nic,model=dp83932,netdev=net0)
  fi

  echo "==> Booting Quadra 800 under qemu-system-m68k..."
  QEMU_AUDIO_DRV=none qemu-system-m68k \
    -M q800,audiodev=audio0 -audiodev none,id=audio0 -m 64 \
    -bios "$QEMU_ROM" \
    -g 800x600x24 \
    -drive "file=$pram,format=raw,if=mtd" \
    -device scsi-hd,scsi-id=0,drive=hd0 \
    -drive "file=$QEMU_DISK,media=disk,format=raw,if=none,id=hd0" \
    "${net_args[@]}" \
    > "$OUT_DIR/qemu.log" 2>&1 &
  QEMU_PID=$!

  local wait_sec="${VM_BOOT_WAIT:-${QEMU_BOOT_WAIT:-45}}"
  echo "==> Waiting ${wait_sec}s for Mac OS to boot and start File Sharing..."
  sleep "$wait_sec"
}

find_macos_vm_window() {
  local preferred="${UTM_VM:-}"
  swift -e '
import CoreGraphics
import Foundation

let preferred = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ""
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []

struct Candidate {
    let wid: Int
    let area: Double
    let priority: Int
}

var best: Candidate?
for w in list {
    let layer = w[kCGWindowLayer as String] as? Int ?? -1
    guard layer == 0 else { continue }
    let owner = w[kCGWindowOwnerName as String] as? String ?? ""
    let name = w[kCGWindowName as String] as? String ?? ""
    let wid = w[kCGWindowNumber as String] as? Int ?? 0
    let bounds = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
    let width = bounds["Width"] as? Double ?? 0
    let height = bounds["Height"] as? Double ?? 0
    guard wid > 0, width >= 300, height >= 200 else { continue }

    var priority = 0
    if owner == "UTM" {
        // Skip the main UTM library window ("UTM") and untitled helper windows
        guard !name.isEmpty, name != "UTM" else { continue }
        if !preferred.isEmpty && name.localizedCaseInsensitiveContains(preferred) {
            priority = 3
        } else {
            priority = 2
        }
    } else if owner.localizedCaseInsensitiveContains("qemu") {
        priority = 1
    } else {
        continue
    }

    let cand = Candidate(wid: wid, area: width * height, priority: priority)
    if let cur = best {
        if cand.priority > cur.priority || (cand.priority == cur.priority && cand.area > cur.area) {
            best = cand
        }
    } else {
        best = cand
    }
}

if let best {
    print(best.wid)
}
' "$preferred" 2>/dev/null || true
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
  if [[ -n "${UTM_VM:-}" ]]; then
    maybe_start_utm
  else
    maybe_start_qemu
  fi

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

  # Capture the UTM VM display window (or plain QEMU fallback) via CoreGraphics + screencapture
  if command -v python3 >/dev/null 2>&1 && python3 -c "import PIL" 2>/dev/null; then
    VM_WIN_ID="$(find_macos_vm_window)"
    if [[ -n "$VM_WIN_ID" ]]; then
      echo "==> Capturing VM display window (CGWindowID=$VM_WIN_ID)..."
      screencapture -l "$VM_WIN_ID" -o "$OUT_DIR/live-vm.png" || true
    fi
    if [[ -f "$OUT_DIR/live-vm.png" && -f "$OUT_DIR/live-finder.png" && -f "$OUT_DIR/live-chooser.png" ]]; then
      python3 - "$OUT_DIR" "$OUTPUT_IMAGE" <<'PY'
import sys, os
from PIL import Image

out_dir, dest = sys.argv[1], sys.argv[2]
W, H = 2640, 1580
canvas = Image.new("RGBA", (W, H), (102, 102, 153, 255))  # Classic Mac OS 9 Lavender

def paste(name, x, y, max_size=None):
    path = os.path.join(out_dir, name)
    if os.path.exists(path):
        im = Image.open(path).convert("RGBA")
        if max_size and (im.width > max_size[0] or im.height > max_size[1]):
            im.thumbnail(max_size, Image.Resampling.LANCZOS)
        canvas.alpha_composite(im, (x, y))

paste("live-vm.png", 48, 48, max_size=(1620, 1260))
paste("live-toolbar.png", 48, 1340)
paste("live-finder.png", 1710, 48)
paste("live-chooser.png", 1500, 790)
paste("live-getinfo.png", 860, 820)

os.makedirs(os.path.dirname(dest), exist_ok=True)
canvas.convert("RGB").save(dest, "PNG", optimize=True)
print(f"==> Wrote composite hero screenshot: {dest}")
PY
    else
      echo "Note: live-vm.png not captured automatically (no open UTM VM display window found; make sure the VM window is on-screen). Individual window PNGs are in $OUT_DIR."
    fi
  else
    echo "Note: Install Pillow (python3 -m pip install pillow) to auto-composite $OUTPUT_IMAGE. Window PNGs are in $OUT_DIR."
  fi
  exit 0
fi

if [[ "$MODE" == "linux" ]]; then
  if [[ "$(uname -s)" != "Linux" ]]; then
    echo "linux mode requires a native Wayland Linux session (Sway + grim). On macOS, run ./scripts/test-wayland-headless.sh --docker." >&2
    exit 1
  fi
  command -v grim >/dev/null 2>&1 || {
    echo "grim is required for native Wayland desktop capture (never use X11/scrot; see ./scripts/test-wayland-headless.sh)." >&2
    exit 1
  }
  build_gui

  OUTPUT_IMAGE="${OUTPUT_IMAGE:-$REPO_ROOT/docs/screenshots/aftertalk-linux.png}"
  READY_FILE="$OUT_DIR/live-ready.txt"
  rm -f "$READY_FILE"

  echo "==> Launching AfterTalkGUI natively on Wayland (SDL_VIDEODRIVER=wayland)..."
  SDL_VIDEODRIVER=wayland \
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
  grim "$OUTPUT_IMAGE"
  kill "$GUI_PID" 2>/dev/null || true
  wait "$GUI_PID" 2>/dev/null || true
  echo "==> Wrote native Wayland Linux README screenshot: $OUTPUT_IMAGE"
fi
