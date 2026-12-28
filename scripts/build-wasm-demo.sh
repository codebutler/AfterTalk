#!/usr/bin/env bash
# Assemble the zero-install AfterTalk browser virtual AppleTalk LAN demo:
#   - Real `AfterTalkGUI.wasm` (Swift + Dear ImGui + Mac OS 9 Platinum + EtherTalk Phase 2)
#   - Shared pure-JS L2 learning Ethernet switch + Classic Mac OS desktop shell
#   - Optional local staging of Basilisk II WASM + ROM + System 7.5.5 disk from Yore (`~/code/pc`)
#     OR remote Cloudflare R2 asset hosting via `DEMO_ASSET_BASE_URL`
#
# All staged binaries, ROMs, and disk images live strictly inside gitignored
# `.build-wasm-demo/` and are NEVER committed to git.
#
# Usage:
#   scripts/build-wasm-demo.sh [options] [out-dir]
#
# Options:
#   --debug                  Build AfterTalkGUI.wasm in Debug mode
#   --release                Build AfterTalkGUI.wasm in Release mode (default)
#   --docker                 Run Swift 6.4.4 WASI build inside Docker (`swift:6.4.4-noble`)
#   --skip-wasm-build        Reuse existing `.build-wasm-gui/dist/AfterTalkGUI.wasm`
#   --prebuilt-wasm PATH     Stage demo from a prebuilt AfterTalkGUI.wasm without invoking Swift
#   --yore-dir PATH          Stage Basilisk II WASM + ROM + disk from local Yore checkout (default: ~/code/pc)
#   --asset-base-url URL     Configure remote asset base URL in staged machines.json (or env DEMO_ASSET_BASE_URL)
#   --serve [PORT]           Serve staged demo over local HTTP with COOP/COEP headers (default port 8080)
set -euo pipefail
ORIG_PWD="$PWD"
cd "$(dirname "$0")/.."

CONFIG="release"
USE_DOCKER=0
SKIP_WASM_BUILD=0
PREBUILT_WASM=""
YORE_DIR="${YORE_REPO_DIR:-$HOME/code/pc}"
ASSET_BASE_URL="${DEMO_ASSET_BASE_URL:-}"
SERVE_PORT=""
OUT_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --debug) CONFIG="debug"; shift ;;
    --release) CONFIG="release"; shift ;;
    --docker) USE_DOCKER=1; shift ;;
    --skip-wasm-build) SKIP_WASM_BUILD=1; shift ;;
    --prebuilt-wasm)
      PREBUILT_WASM="$2"
      shift 2
      ;;
    --yore-dir)
      YORE_DIR="$2"
      shift 2
      ;;
    --asset-base-url)
      ASSET_BASE_URL="$2"
      shift 2
      ;;
    --serve)
      SERVE_PORT="8080"
      if [[ $# -gt 1 && "$2" =~ ^[0-9]+$ ]]; then
        SERVE_PORT="$2"
        shift
      fi
      shift
      ;;
    -*)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
    *)
      OUT_DIR="$1"
      shift
      ;;
  esac
done

GUI_DIST=".build-wasm-gui/dist"
OUT="${OUT_DIR:-.build-wasm-demo/dist}"
mkdir -p "$OUT/assets/Fonts" "$OUT/assets/Icons"

if [[ -n "$PREBUILT_WASM" ]]; then
  if [[ "$PREBUILT_WASM" != /* && ! -f "$PREBUILT_WASM" && -f "$ORIG_PWD/$PREBUILT_WASM" ]]; then
    PREBUILT_WASM="$ORIG_PWD/$PREBUILT_WASM"
  fi
  if [[ ! -f "$PREBUILT_WASM" || ! -s "$PREBUILT_WASM" ]]; then
    echo "Error: --prebuilt-wasm file missing or empty: $PREBUILT_WASM" >&2
    exit 1
  fi
  echo "==> Assembling AfterTalk browser virtual AppleTalk LAN demo in $OUT (from prebuilt WASM: $PREBUILT_WASM)..."
  cp "$PREBUILT_WASM" "$OUT/AfterTalkGUI.wasm"
  cp scripts/wasm/gui/wasi-shim.js scripts/wasm/gui/webgl-imgui.js "$OUT/"
  cp Sources/AfterTalkGUI/Resources/Fonts/Charcoal.ttf Sources/AfterTalkGUI/Resources/Fonts/Geneva.ttf "$OUT/assets/Fonts/"
  cp Sources/AfterTalkGUI/Resources/Icons/*.png "$OUT/assets/Icons/"
  # Generate icons-manifest.json before copying app-icon*.png so it matches scripts/build-wasm-gui.sh 100%
  python3 - "$OUT/assets/Icons" "$OUT/assets/icons-manifest.json" <<'PY'
import json, pathlib, sys
icons_dir = pathlib.Path(sys.argv[1])
names = sorted(p.stem for p in icons_dir.glob("*.png"))
pathlib.Path(sys.argv[2]).write_text(json.dumps(names, indent=2) + "\n")
PY
else
  if [[ "$SKIP_WASM_BUILD" == "0" ]]; then
    BUILD_ARGS=("--$CONFIG")
    [[ "$USE_DOCKER" == "1" ]] && BUILD_ARGS+=(--docker)
    scripts/build-wasm-gui.sh "${BUILD_ARGS[@]}" "$GUI_DIST"
  elif [[ ! -f "$GUI_DIST/AfterTalkGUI.wasm" ]]; then
    echo "Error: --skip-wasm-build specified but $GUI_DIST/AfterTalkGUI.wasm does not exist." >&2
    exit 1
  fi

  echo "==> Assembling AfterTalk browser virtual AppleTalk LAN demo in $OUT..."
  cp "$GUI_DIST/AfterTalkGUI.wasm" "$OUT/AfterTalkGUI.wasm"
  cp "$GUI_DIST/wasi-shim.js" "$GUI_DIST/webgl-imgui.js" "$OUT/"
  cp -R "$GUI_DIST/assets/." "$OUT/assets/"
fi
for app_icon in website/public/app-icon.png website/public/app-icon-dark.png; do
  if [[ -f "$app_icon" ]]; then
    cp "$app_icon" "$OUT/assets/Icons/"
  fi
done

# Copy browser desktop shell, L2 learning switch, virtual TCP/IP stack (`vnet/`),
# browser P2P fabric (`p2p-bridge.mjs`), Ghostty terminal + YoreFS, COOP/COEP SW shim,
# and emulator harnesses
mkdir -p "$OUT/vnet" "$OUT/vendor/ghostty" "$OUT/vendor/busybox"
cp scripts/wasm/demo/index.html \
   scripts/wasm/demo/boot.js \
   scripts/wasm/demo/sw.js \
   scripts/wasm/demo/profile-lock.mjs \
   scripts/wasm/demo/persistence.mjs \
   scripts/wasm/demo/desktop.mjs \
   scripts/wasm/demo/aftertalk-host.mjs \
   scripts/wasm/demo/yorefs.mjs \
   scripts/wasm/demo/aft-cli.mjs \
   scripts/wasm/demo/sync-vfs-bridge.mjs \
   scripts/wasm/demo/busybox-worker.mjs \
   scripts/wasm/demo/busybox-shell.mjs \
   scripts/wasm/demo/terminal-host.mjs \
   scripts/wasm/demo/fs-access-bridge.mjs \
   scripts/wasm/demo/webaudio-ana.mjs \
   scripts/wasm/demo/gs-worker.mjs \
   scripts/wasm/demo/print-pdf-manager.mjs \
   scripts/wasm/demo/webmcp-bridge.mjs \
   scripts/wasm/demo/webserial-bridge.mjs \
   scripts/wasm/demo/l2-switch.mjs \
   scripts/wasm/demo/p2p-crypto.mjs \
   scripts/wasm/demo/p2p-nostr.mjs \
   scripts/wasm/demo/p2p-bridge.mjs \
   scripts/wasm/demo/basilisk-protocol.mjs \
   scripts/wasm/demo/basilisk-ether-ring.mjs \
   scripts/wasm/demo/basilisk-prefs.mjs \
   scripts/wasm/demo/sheepshaver-prefs.mjs \
   scripts/wasm/demo/basilisk-keymap.mjs \
   scripts/wasm/demo/basilisk-worker.mjs \
   scripts/wasm/demo/basilisk-host.mjs \
   scripts/wasm/demo/snow-worker.mjs \
   scripts/wasm/demo/snow-host.mjs \
   scripts/wasm/demo/happy-mac-32.png \
   scripts/wasm/demo/system6-32.png \
   scripts/wasm/demo/macos9-32.png \
   scripts/wasm/demo/terminal-32.png \
   scripts/wasm/demo/machines.json \
   "$OUT/"
cp scripts/wasm/demo/vendor/ghostty/ghostty.mjs \
   scripts/wasm/demo/vendor/ghostty/ghostty-vt.wasm \
   scripts/wasm/demo/vendor/ghostty/LICENSE \
   "$OUT/vendor/ghostty/"
cp scripts/wasm/demo/vendor/busybox/sh.wasm \
   scripts/wasm/demo/vendor/busybox/busybox.wasm \
   scripts/wasm/demo/vendor/busybox/applets.json \
   scripts/wasm/demo/vendor/busybox/LICENSE \
   "$OUT/vendor/busybox/"
cp scripts/wasm/demo/vnet/codecs.mjs \
   scripts/wasm/demo/vnet/dhcp.mjs \
   scripts/wasm/demo/vnet/dns.mjs \
   scripts/wasm/demo/vnet/tcp.mjs \
   scripts/wasm/demo/vnet/wisp.mjs \
   scripts/wasm/demo/vnet/router.mjs \
   "$OUT/vnet/"

# Optionally rewrite assetBaseUrl for remote R2 / CDN hosting
if [[ -n "$ASSET_BASE_URL" ]]; then
  echo "==> Configuring remote machine asset base URL: $ASSET_BASE_URL"
  python3 - "$OUT/machines.json" "$ASSET_BASE_URL" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
data = json.loads(p.read_text())
base = sys.argv[2]
normalized = base if base.endswith("/") else base + "/"
data["assetBaseUrl"] = normalized
p.write_text(json.dumps(data, indent=2) + "\n")
PY
else
  # Stage local Basilisk II WASM + ROM + System 7.5.5 disk into gitignored `.build-wasm-demo/`
  BASILISK_SRC="$YORE_DIR/vendor/basiliskii"
  if [[ -d "$BASILISK_SRC" ]]; then
    mkdir -p "$OUT/machines/basiliskii"
    echo "==> Staging Basilisk II engine, Quadra 650 ROM & System 7.5.5 disk from $BASILISK_SRC (gitignored)..."
    for f in BasiliskII.mjs BasiliskII.wasm Quadra-650.rom; do
      if [[ -f "$BASILISK_SRC/$f" ]]; then
        cp "$BASILISK_SRC/$f" "$OUT/machines/basiliskii/$f"
      fi
    done
    # Stage local System-7.5.HD.dsk under the current cache-busted disk filename from machines.json
    if [[ -f "$BASILISK_SRC/System-7.5.HD.dsk" ]]; then
      cp "$BASILISK_SRC/System-7.5.HD.dsk" "$OUT/machines/basiliskii/System-7.5-v2.HD.dsk"
    fi
    # Optionally stage local Mac OS 8.1 disk image if MACOS81_DISK_PATH is provided
    if [[ -n "${MACOS81_DISK_PATH:-}" && -f "$MACOS81_DISK_PATH" ]]; then
      cp "$MACOS81_DISK_PATH" "$OUT/machines/basiliskii/MacOS-8.1-v1.HD.dsk"
    fi
    # Remove Basilisk II ExtFS (`File System Manager`) and stale `Users & Groups Data File`
    # from the staged throwaway copy (never modifying the source image) so System 7.5.5
    # Personal File Sharing can start cleanly out of the box without hitting ExtFS PDS errors.
    if [[ -f "$OUT/machines/basiliskii/System-7.5-v2.HD.dsk" ]] && command -v hmount >/dev/null 2>&1 && command -v hdel >/dev/null 2>&1; then
      echo "==> Preparing staged System-7.5-v2.HD.dsk for live System 7.5.5 Personal File Sharing..."
      hmount "$OUT/machines/basiliskii/System-7.5-v2.HD.dsk" >/dev/null
      hdel ":System Folder:Extensions:File System Manager" >/dev/null 2>&1 || true
      hdel ":System Folder:Preferences:Users & Groups Data File" >/dev/null 2>&1 || true
      hdel ":System Folder:Startup Items:Infinite HD" >/dev/null 2>&1 || true
      humount >/dev/null
    fi
    # Point locally staged machines.json at ./machines/ while keeping defaultAssetBaseUrl intact
    python3 - "$OUT/machines.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
data = json.loads(p.read_text())
data["assetBaseUrl"] = "./machines/"
p.write_text(json.dumps(data, indent=2) + "\n")
PY
  else
    echo "==> Note: $BASILISK_SRC not found; staged demo will use defaultAssetBaseUrl from machines.json."
  fi
fi

echo "==> Staged demo ready in $OUT"

if [[ -n "$SERVE_PORT" ]]; then
  echo "==> Serving AfterTalk Browser Virtual AppleTalk LAN Demo at http://127.0.0.1:$SERVE_PORT/ (COOP/COEP enabled)"
  exec node - "$OUT" "$SERVE_PORT" <<'JS'
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const rootDir = path.resolve(process.argv[2]);
const port = Number(process.argv[3] || 8080);
const MIME = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.wasm': 'application/wasm',
  '.png': 'image/png',
  '.ttf': 'font/ttf',
  '.rom': 'application/octet-stream',
  '.dsk': 'application/octet-stream',
  '.hda': 'application/octet-stream',
  '.bin': 'application/octet-stream',
  '.img': 'application/octet-stream',
};

const server = http.createServer((req, res) => {
  const urlPath = decodeURIComponent((req.url || '/').split('?')[0]);
  const rel = urlPath === '/' ? 'index.html' : urlPath.replace(/^\/+/, '');
  const full = path.resolve(rootDir, rel);
  if (!full.startsWith(rootDir) || !fs.existsSync(full) || fs.statSync(full).isDirectory()) {
    res.writeHead(404);
    res.end('Not found');
    return;
  }
  const stat = fs.statSync(full);
  const ext = path.extname(full).toLowerCase();
  const baseHeaders = {
    'Content-Type': MIME[ext] || 'application/octet-stream',
    'Accept-Ranges': 'bytes',
    'Cache-Control': 'no-store',
    'Cross-Origin-Opener-Policy': 'same-origin',
    'Cross-Origin-Embedder-Policy': 'require-corp',
    'Cross-Origin-Resource-Policy': 'cross-origin',
  };
  const range = req.headers.range;
  if (range) {
    const m = range.match(/^bytes=(\d*)-(\d*)$/);
    if (m) {
      const start = m[1] ? Number(m[1]) : 0;
      const end = m[2] ? Math.min(stat.size - 1, Number(m[2])) : stat.size - 1;
      if (start <= end && start < stat.size) {
        res.writeHead(206, {
          ...baseHeaders,
          'Content-Range': `bytes ${start}-${end}/${stat.size}`,
          'Content-Length': String(end - start + 1),
        });
        fs.createReadStream(full, { start, end }).pipe(res);
        return;
      }
    }
  }
  res.writeHead(200, { ...baseHeaders, 'Content-Length': String(stat.size) });
  fs.createReadStream(full).pipe(res);
});
server.listen(port, '127.0.0.1');
JS
fi
