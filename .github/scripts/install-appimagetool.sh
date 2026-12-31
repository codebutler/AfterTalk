#!/usr/bin/env bash
# Install a pinned appimagetool, and the AppImage runtime it puts in front of each image, into "$1",
# refusing a download whose checksum differs. Without the runtime file, appimagetool would fetch
# whatever version is newest at that moment. To update: change the versions and the four sums.
set -euo pipefail

DEST="${1:?usage: install-appimagetool.sh <directory>}"
TOOL_VERSION="1.9.0"
RUNTIME_VERSION="20251108"

ARCH="$(uname -m)"
case "$ARCH" in
  x86_64)
    TOOL_SHA256=46fdd785094c7f6e545b61afcfb0f3d98d8eab243f644b4b17698c01d06083d1
    RUNTIME_SHA256=2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d ;;
  aarch64)
    TOOL_SHA256=04f45ea45b5aa07bb2b071aed9dbf7a5185d3953b11b47358c1311f11ea94a96
    RUNTIME_SHA256=00cbdfcf917cc6c0ff6d3347d59e0ca1f7f45a6df1a428a0d6d8a78664d87444 ;;
  *) echo "::error::No pinned appimagetool for ${ARCH}" >&2; exit 1 ;;
esac

mkdir -p "$DEST"
BASE="https://github.com/AppImage"
curl -fsSL --retry 3 -o "$DEST/appimagetool" \
  "${BASE}/appimagetool/releases/download/${TOOL_VERSION}/appimagetool-${ARCH}.AppImage"
curl -fsSL --retry 3 -o "$DEST/appimage-runtime" \
  "${BASE}/type2-runtime/releases/download/${RUNTIME_VERSION}/runtime-${ARCH}"
printf '%s  %s\n' "$TOOL_SHA256" "$DEST/appimagetool" "$RUNTIME_SHA256" "$DEST/appimage-runtime" \
  | sha256sum -c -
chmod 755 "$DEST/appimagetool"
