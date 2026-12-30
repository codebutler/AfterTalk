#!/usr/bin/env bash
#
# generate-screenshot-review.sh — Generate AfterTalk's full-app Light & Dark
# 2x Retina interactive screenshot review & annotation HTML + Icons plates.
#
# 100% Headless Offscreen Metal Only: always runs AfterTalkGUI with
# AFTERTALK_CAPTURE_DIR, AFTERTALK_FORCE_ACTIVE=1, and an isolated temporary
# $HOME (never passes AFTERTALK_VISIBLE_CAPTURE=1 or opens host GUI windows).
#
# Usage:
#   ./scripts/generate-screenshot-review.sh [options]
#
# Options:
#   --output <dir>   Output directory (default: /tmp/aftertalk-screenshot-review)
#   --binary <path>  Prebuilt AfterTalkGUI binary (skips swift build)
#   --skip-build     Reuse existing .build/debug/AfterTalkGUI without rebuilding
#   --icons-only     Only render Light & Dark Platinum Icons plates + HTML (fast)
#   --no-icons       Skip Icons plate rendering
#   --with-wasm      Also rebuild AfterTalkGUI.wasm via Docker and capture live
#                    Browser /admin/ Light & Dark via headless Chrome
#   --sync-website   Sync freshly captured Light & Dark GUI screenshots into
#                    website/public/gui/{light,dark}/ (and shared icons into
#                    website/public/icons/), preserving external platform captures
#   --jobs <n>       Max concurrent headless capture passes (default: 3)
#   --open           Open generated aftertalk-screenshot-review.html in browser
#   -h, --help       Show this help message

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUT_DIR="/tmp/aftertalk-screenshot-review"
BINARY_PATH=""
SKIP_BUILD=0
ICONS_ONLY=0
NO_ICONS=0
WITH_WASM=0
SYNC_WEBSITE=0
OPEN_AFTER=0
JOBS=3

usage() {
  sed -n '3,29p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output)
      [[ $# -ge 2 ]] || { echo "Error: --output requires a directory path" >&2; exit 1; }
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --output=*)
      OUTPUT_DIR="${1#--output=}"
      shift
      ;;
    --binary)
      [[ $# -ge 2 ]] || { echo "Error: --binary requires a binary path" >&2; exit 1; }
      BINARY_PATH="$2"
      shift 2
      ;;
    --binary=*)
      BINARY_PATH="${1#--binary=}"
      shift
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --icons-only)
      ICONS_ONLY=1
      shift
      ;;
    --no-icons)
      NO_ICONS=1
      shift
      ;;
    --with-wasm)
      WITH_WASM=1
      shift
      ;;
    --sync-website)
      SYNC_WEBSITE=1
      shift
      ;;
    --jobs)
      [[ $# -ge 2 ]] || { echo "Error: --jobs requires a number" >&2; exit 1; }
      JOBS="$2"
      shift 2
      ;;
    --jobs=*)
      JOBS="${1#--jobs=}"
      shift
      ;;
    --open)
      OPEN_AFTER=1
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      echo "Unknown option: $1" >&2
      echo "Run '$0 --help' for usage." >&2
      exit 1
      ;;
  esac
done

if [[ "$ICONS_ONLY" == "1" && "$NO_ICONS" == "1" ]]; then
  echo "Error: --icons-only and --no-icons cannot be used together." >&2
  exit 1
fi

if [[ "$ICONS_ONLY" == "1" && "$SYNC_WEBSITE" == "1" ]]; then
  echo "Error: --icons-only and --sync-website cannot be used together (sync requires full GUI captures)." >&2
  exit 1
fi

command -v python3 >/dev/null 2>&1 || {
  echo "Error: python3 is required." >&2
  exit 1
}

mkdir -p "$OUTPUT_DIR"

# Explicitly ensure AFTERTALK_VISIBLE_CAPTURE is never inherited
unset AFTERTALK_VISIBLE_CAPTURE

if [[ "$ICONS_ONLY" == "0" ]]; then
  if [[ -n "$BINARY_PATH" ]]; then
    if [[ ! -x "$BINARY_PATH" ]]; then
      echo "Error: Specified binary is not executable: $BINARY_PATH" >&2
      exit 1
    fi
  elif [[ "$SKIP_BUILD" == "1" ]]; then
    BINARY_PATH="$REPO_ROOT/.build/debug/AfterTalkGUI"
    if [[ ! -x "$BINARY_PATH" ]]; then
      echo "Error: --skip-build was set, but $BINARY_PATH does not exist. Build first or omit --skip-build." >&2
      exit 1
    fi
  else
    echo "==> Building AfterTalkGUI (swift build --disable-index-store --product AfterTalkGUI)..."
    BUILD_LOG="$OUTPUT_DIR/.build-gui.log"
    if ! (cd "$REPO_ROOT" && swift build --disable-index-store --product AfterTalkGUI > "$BUILD_LOG" 2>&1); then
      echo "Error: swift build failed. Tail of $BUILD_LOG:" >&2
      tail -n 40 "$BUILD_LOG" >&2
      exit 1
    fi
    rm -f "$BUILD_LOG"
    BINARY_PATH="$REPO_ROOT/.build/debug/AfterTalkGUI"
  fi
fi

PY_ARGS=(
  "$REPO_ROOT/scripts/screenshot-review/build_review.py"
  --repo-root "$REPO_ROOT"
  --output "$OUTPUT_DIR"
  --jobs "$JOBS"
)

if [[ "$ICONS_ONLY" == "1" ]]; then
  PY_ARGS+=(--icons-only)
else
  PY_ARGS+=(--binary "$BINARY_PATH")
fi

if [[ "$NO_ICONS" == "1" ]]; then
  PY_ARGS+=(--no-icons)
fi

if [[ "$WITH_WASM" == "1" ]]; then
  PY_ARGS+=(--with-wasm)
fi

if [[ "$SYNC_WEBSITE" == "1" ]]; then
  PY_ARGS+=(--sync-website)
fi

python3 "${PY_ARGS[@]}"

REVIEW_HTML="$OUTPUT_DIR/aftertalk-screenshot-review.html"
echo ""
echo "Ready: file://$(cd "$OUTPUT_DIR" && pwd)/aftertalk-screenshot-review.html"

if [[ "$OPEN_AFTER" == "1" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    open "$REVIEW_HTML"
  elif command -v xdg-open >/dev/null 2>&1; then
    xdg-open "$REVIEW_HTML" >/dev/null 2>&1 &
  else
    echo "Note: Could not find 'open' or 'xdg-open' to launch browser automatically." >&2
  fi
fi
