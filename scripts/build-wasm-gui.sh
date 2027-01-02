#!/usr/bin/env bash
# Build the real AfterTalk GUI (`AfterTalkGUI`) to WebAssembly (`wasm32-unknown-wasip1`)
# and assemble a self-contained browser bundle (`index.html`, WebGL2 host, fonts, icons, `.wasm`).
#
# Usage:
#   scripts/build-wasm-gui.sh [options] [out-dir]
#
# Options:
#   --debug        Build in Debug mode (faster iteration, larger .wasm)
#   --docker       Run the Swift 6.4.4 WASI build inside Docker (`swift:6.4.4-noble`)
#   --serve [PORT] Start a local HTTP preview server after building (default port 8080)
#
# Native prerequisites (without --docker):
#   - swift.org Swift 6.4.4 toolchain with `swift-6.4.4-RELEASE_wasm` SDK installed
#   - Optional: `wasm-opt` (binaryen) on PATH for extra size reduction
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="release"
USE_DOCKER=0
SERVE_PORT=""
OUT_DIR=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --debug) CONFIG="debug"; shift ;;
    --release) CONFIG="release"; shift ;;
    --docker) USE_DOCKER=1; shift ;;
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

SCRATCH="${SCRATCH_PATH:-.build-wasm-gui}"
OUT="${OUT_DIR:-$SCRATCH/dist}"
mkdir -p "$OUT/assets/Fonts" "$OUT/assets/Icons"

EXTRA_LINKER_ARGS=()
if [[ "$CONFIG" == "release" ]]; then
  EXTRA_LINKER_ARGS+=(-Xlinker --strip-debug)
fi

if [[ "$USE_DOCKER" == "1" ]]; then
  SDK_VOL="${AFTERTALK_WASM_SDK_VOLUME:-aftertalk-wasm-sdk}"
  BUILD_VOL="${AFTERTALK_WASM_BUILD_VOLUME:-aftertalk-wasm-build}"
  STRIP_FLAG=""
  if [[ "$CONFIG" == "release" ]]; then
    STRIP_FLAG="-Xlinker --strip-debug"
  fi
  echo "==> Building AfterTalkGUI.wasm ($CONFIG) inside Docker (swift:6.4.4-noble)..."
  docker run --rm \
    -v "$PWD:/work" \
    -v "$SDK_VOL:/root/.swiftpm" \
    -v "$BUILD_VOL:/wasm-build" \
    -w /work \
    -e AFTERTALK_ENABLE_WASM_GUI=1 \
    -e AFTERTALK_WASM_LIBC_INCLUDE=/root/.swiftpm/swift-sdks/swift-6.4.4-RELEASE_wasm.artifactbundle/swift-6.4.4-RELEASE_wasm/wasm32-unknown-wasip1/WASI.sdk/include/wasm32-wasip1 \
    swift:6.4.4-noble \
    bash -c "
      set -euo pipefail
      if [ ! -d /root/.swiftpm/swift-sdks/swift-6.4.4-RELEASE_wasm.artifactbundle ]; then
        swift sdk install \
          https://download.swift.org/swift-6.4.4-release/wasm-sdk/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE_wasm.artifactbundle.tar.gz \
          --checksum 01e9c7af493f398d545050d5279901fff0fd9f3d0bd2fb345fd5ea862063a734
      fi
      SDK=/root/.swiftpm/swift-sdks/swift-6.4.4-RELEASE_wasm.artifactbundle/swift-6.4.4-RELEASE_wasm/wasm32-unknown-wasip1
      swift build -c '$CONFIG' --disable-index-store --product AfterTalkGUI \
        --swift-sdk swift-6.4.4-RELEASE_wasm \
        --scratch-path /wasm-build/gui-libs \
        -Xlinker -L -Xlinker \"\$SDK/swift.xctoolchain/usr/lib/swift/wasi\" \
        $STRIP_FLAG
      BIN=\$(swift build -c '$CONFIG' --disable-index-store --product AfterTalkGUI \
        --swift-sdk swift-6.4.4-RELEASE_wasm \
        --scratch-path /wasm-build/gui-libs --show-bin-path)/AfterTalkGUI.wasm
      cp \"\$BIN\" '/work/$OUT/AfterTalkGUI.raw.wasm'
    "
else
  SDK_ARGS=(--swift-sdk swift-6.4.4-RELEASE_wasm)
  [[ -n "${SWIFT_SDKS_PATH:-}" ]] && SDK_ARGS+=(--swift-sdks-path "$SWIFT_SDKS_PATH")

  # SwiftPM resolves its default SDK directory via getpwuid() (e.g. /root/.swiftpm/swift-sdks
  # in Docker / GitHub Actions containers even when $HOME is overridden to /github/home).
  SDK_REL="swift-6.4.4-RELEASE_wasm.artifactbundle/swift-6.4.4-RELEASE_wasm/wasm32-unknown-wasip1"
  SDK_BASE=""
  PASSWD_HOME="$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6 || true)"
  for candidate in \
    "${SWIFT_SDKS_PATH:-}" \
    "${HOME:-}/.swiftpm/swift-sdks" \
    "${PASSWD_HOME:+$PASSWD_HOME/.swiftpm/swift-sdks}" \
    "/root/.swiftpm/swift-sdks"
  do
    if [[ -n "$candidate" && -d "$candidate/$SDK_REL/WASI.sdk/include/wasm32-wasip1" ]]; then
      SDK_BASE="$candidate/$SDK_REL"
      break
    fi
  done
  if [[ -z "$SDK_BASE" ]]; then
    echo "Error: Could not locate swift-6.4.4-RELEASE_wasm WASI.sdk headers (checked SWIFT_SDKS_PATH, \$HOME, passwd home, /root)." >&2
    exit 1
  fi

  export AFTERTALK_ENABLE_WASM_GUI=1
  export AFTERTALK_WASM_LIBC_INCLUDE="$SDK_BASE/WASI.sdk/include/wasm32-wasip1"

  echo "==> Using WASI SDK at $SDK_BASE"
  echo "==> Building AfterTalkGUI.wasm ($CONFIG)..."
  swift build -c "$CONFIG" --disable-index-store --product AfterTalkGUI \
    --scratch-path "$SCRATCH" "${SDK_ARGS[@]}" \
    -Xlinker -L -Xlinker "$SDK_BASE/swift.xctoolchain/usr/lib/swift/wasi" \
    ${EXTRA_LINKER_ARGS[@]+"${EXTRA_LINKER_ARGS[@]}"}
  BIN="$(swift build -c "$CONFIG" --disable-index-store --product AfterTalkGUI --scratch-path "$SCRATCH" "${SDK_ARGS[@]}" --show-bin-path)/AfterTalkGUI.wasm"
  cp "$BIN" "$OUT/AfterTalkGUI.raw.wasm"
fi

# Optimize with wasm-opt if available, else keep linked output cleanly
if command -v "${WASM_OPT:-wasm-opt}" >/dev/null 2>&1; then
  echo "==> Optimizing with wasm-opt -Oz --strip-debug --strip-producers..."
  "${WASM_OPT:-wasm-opt}" -Oz --strip-debug --strip-producers \
    --enable-bulk-memory --enable-sign-ext --enable-mutable-globals --enable-nontrapping-float-to-int \
    "$OUT/AfterTalkGUI.raw.wasm" -o "$OUT/AfterTalkGUI.wasm"
  rm -f "$OUT/AfterTalkGUI.raw.wasm"
else
  mv "$OUT/AfterTalkGUI.raw.wasm" "$OUT/AfterTalkGUI.wasm"
fi

# Copy browser WebGL2 host & Classic Mac font/icon assets
cp scripts/wasm/gui/index.html scripts/wasm/gui/main.js scripts/wasm/gui/webgl-imgui.js scripts/wasm/gui/wasi-shim.js scripts/wasm/gui/keyboard.js scripts/wasm/gui/file-drop.js scripts/wasm/gui/wasm-memory.js "$OUT/"
# The folder can be from an earlier build, with fonts and icons that are gone since.
rm -rf "${OUT:?}/assets/Fonts" "${OUT:?}/assets/Icons"
mkdir -p "$OUT/assets/Fonts" "$OUT/assets/Icons"
cp Sources/AfterTalkGUI/Resources/Fonts/* "$OUT/assets/Fonts/"
cp Sources/AfterTalkGUI/Resources/Icons/*.png "$OUT/assets/Icons/"

# Generate icons-manifest.json listing every bundled PNG icon name (without .png)
python3 - "$OUT/assets/Icons" "$OUT/assets/icons-manifest.json" <<'PY'
import json, pathlib, sys
icons_dir = pathlib.Path(sys.argv[1])
names = sorted(p.stem for p in icons_dir.glob("*.png"))
pathlib.Path(sys.argv[2]).write_text(json.dumps(names, indent=2) + "\n")
PY

# Report final .wasm sizes (raw + gzip + brotli if available)
python3 - "$OUT/AfterTalkGUI.wasm" <<'PY'
import gzip, pathlib, shutil, subprocess, sys
p = pathlib.Path(sys.argv[1])
raw = p.read_bytes()
gz = gzip.compress(raw, compresslevel=9)
msg = f"==> {p}: {len(raw):,} bytes raw ({len(raw)/1048576:.2f} MiB), {len(gz):,} bytes gzip ({len(gz)/1048576:.2f} MiB)"
if shutil.which("brotli"):
    br = subprocess.check_output(["brotli", "-c", "-q", "6", str(p)])
    msg += f", {len(br):,} bytes brotli ({len(br)/1048576:.2f} MiB)"
print(msg)
PY

if [[ -n "$SERVE_PORT" ]]; then
  echo "==> Serving AfterTalk WebAssembly GUI at http://127.0.0.1:$SERVE_PORT/"
  exec python3 -m http.server "$SERVE_PORT" --directory "$OUT" --bind 127.0.0.1
fi
