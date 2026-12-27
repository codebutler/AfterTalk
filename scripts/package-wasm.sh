#!/usr/bin/env bash
#
# package-wasm.sh — Build, shrink, verify, and version AfterTalkEmbed.wasm
# for release distribution (matching .github/workflows/swift.yml's build-wasm job).
#
# Usage:
#   ./scripts/package-wasm.sh [options]
#
# Options:
#   --version <ver>       Release version (e.g. 1.0.0 or v1.0.0; default: git tag or 1.0.0)
#   --out-dir <dir>       Output directory (default: dist)
#   --skip-build          Skip running scripts/build-wasm.sh (copy from --wasm-input or .build-wasm/dist/AfterTalkEmbed.wasm)
#   --wasm-input <path>   Explicit path to prebuilt AfterTalkEmbed.wasm (used with --skip-build)
#   --help                Show this help message

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION=""
OUT_DIR="${ROOT_DIR}/dist"
SKIP_BUILD=0
WASM_INPUT=""

usage() {
  sed -n '3,16p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      VERSION="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --wasm-input)
      WASM_INPUT="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ -z "$VERSION" ]]; then
  if git -C "$ROOT_DIR" describe --tags --exact-match >/dev/null 2>&1; then
    VERSION="$(git -C "$ROOT_DIR" describe --tags --exact-match)"
  else
    VERSION="1.0.0"
  fi
fi
VERSION="${VERSION#v}"

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

if [[ "$SKIP_BUILD" == "0" ]]; then
  echo "==> Building, shrinking, and verifying AfterTalkEmbed.wasm via scripts/build-wasm.sh..."
  "${ROOT_DIR}/scripts/build-wasm.sh" "${ROOT_DIR}/.build-wasm/dist"
fi

if [[ -z "$WASM_INPUT" ]]; then
  WASM_INPUT="${ROOT_DIR}/.build-wasm/dist/AfterTalkEmbed.wasm"
fi

if [[ ! -f "$WASM_INPUT" ]]; then
  echo "Error: Built WebAssembly module not found at ${WASM_INPUT}" >&2
  exit 1
fi

OUT_NAME="AfterTalkEmbed-${VERSION}.wasm"
OUT_PATH="${OUT_DIR}/${OUT_NAME}"
cp "$WASM_INPUT" "$OUT_PATH"
chmod 644 "$OUT_PATH"

if command -v sha256sum >/dev/null 2>&1; then
  (cd "$OUT_DIR" && sha256sum "$OUT_NAME" > "${OUT_NAME}.sha256")
else
  (cd "$OUT_DIR" && shasum -a 256 "$OUT_NAME" > "${OUT_NAME}.sha256")
fi

size_bytes="$(wc -c < "$OUT_PATH" | tr -d '[:space:]')"
echo "==> WebAssembly release artifact ready:"
echo "  File:     ${OUT_PATH} (${size_bytes} bytes)"
echo "  SHA-256:  $(cat "${OUT_DIR}/${OUT_NAME}.sha256")"
