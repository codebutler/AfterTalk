#!/usr/bin/env bash
# Install a pinned XcodeGen into "$1", refusing a download whose checksum differs. The program is
# "$1/bin/xcodegen" and reads its presets from "$1/share". To update: change VERSION and the sum.
set -euo pipefail

DEST="${1:?usage: install-xcodegen.sh <directory>}"
VERSION="2.49.1"
SHA256=85a9fc411a8d0c1679093b9cd56f6cc4d6b360758eb8a0819cc730e10730f63b

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 -o "$WORK/xcodegen.zip" \
  "https://github.com/yonaskolb/XcodeGen/releases/download/${VERSION}/xcodegen.zip"
ACTUAL="$(shasum -a 256 "$WORK/xcodegen.zip")"
if [ "${ACTUAL%% *}" != "$SHA256" ]; then
  echo "::error::XcodeGen ${VERSION} checksum mismatch" >&2
  exit 1
fi
unzip -q "$WORK/xcodegen.zip" -d "$WORK"
mkdir -p "$DEST"
cp -R "$WORK/xcodegen/bin" "$WORK/xcodegen/share" "$DEST/"
