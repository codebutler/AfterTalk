#!/usr/bin/env bash
#
# generate-icons.sh — Headlessly regenerate every derived AfterTalk app icon
# asset from the native Icon Composer bundle (`Sources/AfterTalkGUI/Resources/AppIcon.icon`).
#
# Requirements (macOS):
#   - Xcode 26+ (provides `Icon Composer.app/Contents/Executables/ictool` and `iconutil`)
#   - ImageMagick (`magick`, for Display P3 -> sRGB 8-bit RGBA PNG conversion)
#
# Usage:
#   ./scripts/generate-icons.sh

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ICON_BUNDLE="${ROOT_DIR}/Sources/AfterTalkGUI/Resources/AppIcon.icon"
ICTOOL="${ICTOOL:-/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool}"
SRGB_PROFILE="/System/Library/ColorSync/Profiles/sRGB Profile.icc"

if [[ ! -d "$ICON_BUNDLE" ]]; then
  echo "Error: Source icon bundle not found: $ICON_BUNDLE" >&2
  exit 1
fi
if [[ ! -x "$ICTOOL" ]]; then
  echo "Error: Xcode Icon Composer ictool not found at: $ICTOOL" >&2
  exit 1
fi
for cmd in magick iconutil; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "Error: Required tool not found in PATH: $cmd" >&2
    exit 1
  fi
done

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aftertalk-icons.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

# Export a single rendition from AppIcon.icon via ictool (16-bit Display P3 PNG)
# and convert cleanly to color-managed 8-bit sRGB RGBA PNG.
export_srgb() {
  local rendition="$1" size="$2" scale="$3" dest="$4"
  local raw="${TMP_DIR}/raw_${rendition}_${size}_${scale}.png"
  "$ICTOOL" "$ICON_BUNDLE" \
    --export-image \
    --output-file "$raw" \
    --platform macOS \
    --rendition "$rendition" \
    --width "$size" \
    --height "$size" \
    --scale "$scale" >/dev/null
  magick "$raw" \
    -profile "$SRGB_PROFILE" \
    -strip \
    -depth 8 \
    -define png:color-type=6 \
    -define png:compression-level=9 \
    "$dest"
}

echo "==> Generating macOS fallback AppIcon.icns..."
ICONSET_DIR="${TMP_DIR}/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
for pair in \
  "16:1:icon_16x16.png" \
  "16:2:icon_16x16@2x.png" \
  "32:1:icon_32x32.png" \
  "32:2:icon_32x32@2x.png" \
  "128:1:icon_128x128.png" \
  "128:2:icon_128x128@2x.png" \
  "256:1:icon_256x256.png" \
  "256:2:icon_256x256@2x.png" \
  "512:1:icon_512x512.png" \
  "512:2:icon_512x512@2x.png"; do
  IFS=: read -r sz sc fname <<< "$pair"
  export_srgb Default "$sz" "$sc" "${ICONSET_DIR}/${fname}"
done
iconutil -c icns "$ICONSET_DIR" -o "${ROOT_DIR}/Sources/AfterTalkGUI/Resources/AppIcon.icns"

echo "==> Generating in-app Light & Dark brand PNGs (Setup Assistant, About, Update dialogs)..."
export_srgb Default 256 1 "${ROOT_DIR}/Sources/AfterTalkGUI/Resources/Icons/aftertalk_128.png"
export_srgb Dark    256 1 "${ROOT_DIR}/Sources/AfterTalkGUI/Resources/Icons/aftertalk_128_dark.png"
export_srgb Default  64 1 "${ROOT_DIR}/Sources/AfterTalkGUI/Resources/Icons/aftertalk_32.png"
export_srgb Dark     64 1 "${ROOT_DIR}/Sources/AfterTalkGUI/Resources/Icons/aftertalk_32_dark.png"

echo "==> Generating Linux hicolor desktop icons (16..512)..."
for sz in 16 32 128 256 512; do
  export_srgb Default "$sz" 1 "${ROOT_DIR}/packaging/arch/icons/hicolor/${sz}x${sz}/apps/aftertalk.png"
done

echo "==> Updating website & README brand icons..."
cp "${ROOT_DIR}/Sources/AfterTalkGUI/Resources/Icons/aftertalk_128.png" "${ROOT_DIR}/website/public/app-icon.png"
cp "${ROOT_DIR}/Sources/AfterTalkGUI/Resources/Icons/aftertalk_128_dark.png" "${ROOT_DIR}/website/public/app-icon-dark.png"
export_srgb Default 180 1 "${ROOT_DIR}/website/public/apple-touch-icon.png"
cp "${ROOT_DIR}/packaging/arch/icons/hicolor/32x32/apps/aftertalk.png" "${ROOT_DIR}/website/public/icons/aftertalk_32.png"
cp "${ROOT_DIR}/website/public/app-icon.png" "${ROOT_DIR}/docs/screenshots/aftertalk-icon.png"
cp "${ROOT_DIR}/website/public/app-icon-dark.png" "${ROOT_DIR}/docs/screenshots/aftertalk-icon-dark.png"

echo "==> Validating Linux hicolor icon dimensions..."
"${ROOT_DIR}/packaging/arch/validate-packaging.sh"

echo "==> Done! All derived icon assets regenerated from AppIcon.icon."
