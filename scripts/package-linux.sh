#!/usr/bin/env bash
#
# package-linux.sh — Build and package AfterTalk for Linux (x86_64 & aarch64):
#   1. Prebuilt tarball: AfterTalk-<version>-linux-<arch>.tar.gz (matches packaging/arch/PKGBUILD-bin)
#   2. Debian package:   aftertalk_<deb_version>_<amd64|arm64>.deb (via dpkg-deb)
#   3. Optional AppImage: AfterTalk-<version>-linux-<arch>.AppImage (if appimagetool is available)
#
# Usage:
#   ./scripts/package-linux.sh [options]
#
# Options:
#   --version <ver>       Release version (e.g. 1.0.0 or v1.0.0; default: git tag or 1.0.0)
#   --arch <arch>         Target architecture: x86_64 or aarch64 (default: uname -m)
#   --out-dir <dir>       Output directory (default: dist)
#   --bin-dir <dir>       Prebuilt binary directory containing aft, AfterTalkGUI, and resources
#   --skip-build          Skip `swift build -c release` (use --bin-dir or existing .build/release)
#   --stage-only          Stage tarball & .deb control/postinst trees without running dpkg-deb or AppImage
#   --stage-dir <dir>     Preserve staged packaging trees in <dir> (implies inspecting staged .deb/tar layout)
#   --no-tar              Skip .tar.gz generation
#   --no-deb              Skip .deb generation
#   --no-appimage         Skip optional AppImage generation
#   --appimage            Require AppImage generation (fail if appimagetool is missing)
#   --help                Show this help message

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION=""
ARCH="$(uname -m)"
OUT_DIR="${ROOT_DIR}/dist"
BIN_DIR=""
SKIP_BUILD=0
STAGE_ONLY=0
KEEP_STAGE_DIR=""
BUILD_TAR=1
BUILD_DEB=1
BUILD_APPIMAGE="auto"

usage() {
  sed -n '3,24p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      VERSION="$2"
      shift 2
      ;;
    --arch)
      ARCH="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --bin-dir)
      BIN_DIR="$2"
      shift 2
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    --stage-only)
      STAGE_ONLY=1
      shift
      ;;
    --stage-dir)
      KEEP_STAGE_DIR="$2"
      shift 2
      ;;
    --no-tar)
      BUILD_TAR=0
      shift
      ;;
    --no-deb)
      BUILD_DEB=0
      shift
      ;;
    --no-appimage)
      BUILD_APPIMAGE="no"
      shift
      ;;
    --appimage)
      BUILD_APPIMAGE="yes"
      shift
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

case "$ARCH" in
  x86_64|amd64)
    ARCH="x86_64"
    DEB_ARCH="amd64"
    ;;
  aarch64|arm64)
    ARCH="aarch64"
    DEB_ARCH="arm64"
    ;;
  *)
    echo "Error: Unsupported Linux architecture '${ARCH}' (expected x86_64 or aarch64)." >&2
    exit 2
    ;;
esac

# Debian version policy: pre-release hyphen sorts before final when written with '~'.
DEB_VERSION="${VERSION//-/\~}"
if [[ ! "$DEB_VERSION" =~ ^[0-9] ]]; then
  DEB_VERSION="0.0.0~${DEB_VERSION}"
fi

DESKTOP_SRC="${ROOT_DIR}/packaging/arch/aftertalk.desktop"
ICONS_SRC="${ROOT_DIR}/packaging/arch/icons/hicolor"
LICENSE_SRC="${ROOT_DIR}/LICENSE"
README_SRC="${ROOT_DIR}/README.md"
NOTICES_SRC="${ROOT_DIR}/THIRD_PARTY_NOTICES.md"

for req in "$DESKTOP_SRC" "$ICONS_SRC" "$LICENSE_SRC" "$README_SRC"; do
  if [[ ! -e "$req" ]]; then
    echo "Error: Required packaging asset missing: $req" >&2
    exit 1
  fi
done

mkdir -p "$OUT_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"

if [[ -n "$KEEP_STAGE_DIR" ]]; then
  mkdir -p "$KEEP_STAGE_DIR"
  WORK_DIR="$(cd "$KEEP_STAGE_DIR" && pwd)"
  CLEANUP_WORK=0
else
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aftertalk-linux-pkg.XXXXXX")"
  CLEANUP_WORK=1
fi

cleanup() {
  if [[ "$CLEANUP_WORK" == "1" ]]; then
    rm -rf "$WORK_DIR"
  fi
}
trap cleanup EXIT

sha256_file() {
  local dir="$1"
  local file="$2"
  if command -v sha256sum >/dev/null 2>&1; then
    (cd "$dir" && sha256sum "$file" > "${file}.sha256")
  else
    (cd "$dir" && shasum -a 256 "$file" > "${file}.sha256")
  fi
}

# ---------------------------------------------------------------------------
# 1. Build Release binaries (`aft` + `AfterTalkGUI`) unless --skip-build
# ---------------------------------------------------------------------------
if [[ "$SKIP_BUILD" == "0" ]]; then
  echo "==> Building Release aft and AfterTalkGUI for Linux (${ARCH})..."
  export AFTERTALK_ENABLE_LINUX_GUI=1
  (cd "$ROOT_DIR" && swift build -c release --product aft)
  (cd "$ROOT_DIR" && swift build -c release --product AfterTalkGUI)
  if [[ -z "$BIN_DIR" ]]; then
    BIN_DIR="$(cd "$ROOT_DIR" && AFTERTALK_ENABLE_LINUX_GUI=1 swift build -c release --show-bin-path)"
  fi
else
  if [[ -z "$BIN_DIR" ]]; then
    BIN_DIR="$(cd "$ROOT_DIR" && AFTERTALK_ENABLE_LINUX_GUI=1 swift build -c release --show-bin-path)"
  fi
fi

AFT_BIN="${BIN_DIR}/aft"
GUI_BIN="${BIN_DIR}/AfterTalkGUI"
GUI_RES="${BIN_DIR}/AfterTalk_AfterTalkGUI.resources"

for path in "$AFT_BIN" "$GUI_BIN"; do
  if [[ ! -f "$path" ]]; then
    echo "Error: Expected binary not found: $path" >&2
    exit 1
  fi
done

if [[ ! -d "$GUI_RES" ]]; then
  echo "Error: Expected SwiftPM resource bundle not found: $GUI_RES" >&2
  exit 1
fi

# Helper: populate standard FHS layout under a given prefix directory (e.g. root or root/usr)
install_fhs_payload() {
  local prefix="$1"
  mkdir -p "${prefix}/bin" "${prefix}/share/aftertalk" "${prefix}/share/applications"

  install -m 755 "$AFT_BIN" "${prefix}/bin/aft"
  install -m 755 "$GUI_BIN" "${prefix}/bin/AfterTalkGUI"

  rm -rf "${prefix}/share/aftertalk/AfterTalk_AfterTalkGUI.resources"
  cp -R "$GUI_RES" "${prefix}/share/aftertalk/AfterTalk_AfterTalkGUI.resources"
  find "${prefix}/share/aftertalk/AfterTalk_AfterTalkGUI.resources" -type d -exec chmod 755 {} +
  find "${prefix}/share/aftertalk/AfterTalk_AfterTalkGUI.resources" -type f -exec chmod 644 {} +

  install -m 644 "$DESKTOP_SRC" "${prefix}/share/applications/aftertalk.desktop"

  local size
  for size in 16 32 128 256 512; do
    local icon_src="${ICONS_SRC}/${size}x${size}/apps/aftertalk.png"
    local icon_dst="${prefix}/share/icons/hicolor/${size}x${size}/apps"
    mkdir -p "$icon_dst"
    install -m 644 "$icon_src" "${icon_dst}/aftertalk.png"
  done
}

# ---------------------------------------------------------------------------
# 2. Prebuilt .tar.gz (`AfterTalk-<version>-linux-<arch>.tar.gz`)
#    Matches packaging/arch/PKGBUILD-bin seamlessly.
# ---------------------------------------------------------------------------
TAR_ROOT_NAME="AfterTalk-${VERSION}-linux-${ARCH}"
TAR_STAGE="${WORK_DIR}/tar/${TAR_ROOT_NAME}"
TAR_NAME="${TAR_ROOT_NAME}.tar.gz"
TAR_PATH="${OUT_DIR}/${TAR_NAME}"

if [[ "$BUILD_TAR" == "1" ]]; then
  echo "==> Packaging ${TAR_NAME}..."
  rm -rf "$TAR_STAGE"
  mkdir -p "$TAR_STAGE"
  install_fhs_payload "$TAR_STAGE"
  install -m 644 "$README_SRC" "${TAR_STAGE}/README.md"
  install -m 644 "$LICENSE_SRC" "${TAR_STAGE}/LICENSE"
  if [[ -f "$NOTICES_SRC" ]]; then
    install -m 644 "$NOTICES_SRC" "${TAR_STAGE}/THIRD_PARTY_NOTICES.md"
  fi

  tar -czf "$TAR_PATH" -C "${WORK_DIR}/tar" "$TAR_ROOT_NAME"
  sha256_file "$OUT_DIR" "$TAR_NAME"
  echo "  OK: ${TAR_PATH}"
fi

# ---------------------------------------------------------------------------
# 3. Debian .deb (`aftertalk_<deb_version>_<amd64|arm64>.deb`)
# ---------------------------------------------------------------------------
DEB_STAGE="${WORK_DIR}/deb"
DEB_NAME="aftertalk_${DEB_VERSION}_${DEB_ARCH}.deb"
DEB_PATH="${OUT_DIR}/${DEB_NAME}"

if [[ "$BUILD_DEB" == "1" ]]; then
  echo "==> Staging Debian package ${DEB_NAME}..."
  rm -rf "$DEB_STAGE"
  mkdir -p "${DEB_STAGE}/DEBIAN" "${DEB_STAGE}/usr/share/doc/aftertalk"
  install_fhs_payload "${DEB_STAGE}/usr"
  install -m 644 "$README_SRC" "${DEB_STAGE}/usr/share/doc/aftertalk/README.md"
  install -m 644 "$LICENSE_SRC" "${DEB_STAGE}/usr/share/doc/aftertalk/copyright"
  if [[ -f "$NOTICES_SRC" ]]; then
    install -m 644 "$NOTICES_SRC" "${DEB_STAGE}/usr/share/doc/aftertalk/THIRD_PARTY_NOTICES.md"
  fi

  INSTALLED_SIZE_KB="$(du -sk "${DEB_STAGE}/usr" | awk '{print $1}')"

  cat > "${DEB_STAGE}/DEBIAN/control" <<EOF
Package: aftertalk
Version: ${DEB_VERSION}
Section: net
Priority: optional
Architecture: ${DEB_ARCH}
Installed-Size: ${INSTALLED_SIZE_KB}
Maintainer: Eric Butler <eric@codebutler.com>
Homepage: https://github.com/codebutler/AfterTalk
Depends: libsdl3-0 | libsdl3, libgl1, libpng16-16t64 | libpng16-16, fuse3
Recommends: ghostscript, cups-client, xdg-utils, zenity, libnotify-bin
Description: Classic Mac OS AppleTalk, AFP, and PAP toolkit
 AfterTalk connects modern Linux and macOS systems to vintage Macs running
 Classic Mac OS (System 7, 8, or 9) via AFP, AppleTalk, and PAP protocols.
 Includes both the Platinum Finder/Chooser GUI (AfterTalkGUI) and CLI (aft),
 plus FUSE 3 volume mounting and rootless native EtherTalk capabilities.
EOF
  chmod 644 "${DEB_STAGE}/DEBIAN/control"

  cat > "${DEB_STAGE}/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e

case "$1" in
  configure)
    if command -v setcap >/dev/null 2>&1; then
      setcap cap_net_raw,cap_net_admin=eip /usr/bin/aft /usr/bin/AfterTalkGUI 2>/dev/null || true
    fi
    if command -v gtk-update-icon-cache >/dev/null 2>&1; then
      gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor 2>/dev/null || true
    fi
    if command -v update-desktop-database >/dev/null 2>&1; then
      update-desktop-database -q /usr/share/applications 2>/dev/null || true
    fi
    ;;
esac

exit 0
EOF
  chmod 755 "${DEB_STAGE}/DEBIAN/postinst"

  cat > "${DEB_STAGE}/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e

case "$1" in
  remove|purge)
    if command -v gtk-update-icon-cache >/dev/null 2>&1; then
      gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor 2>/dev/null || true
    fi
    if command -v update-desktop-database >/dev/null 2>&1; then
      update-desktop-database -q /usr/share/applications 2>/dev/null || true
    fi
    ;;
esac

exit 0
EOF
  chmod 755 "${DEB_STAGE}/DEBIAN/postrm"

  if [[ "$STAGE_ONLY" == "1" ]]; then
    echo "  OK: Staged .deb tree at ${DEB_STAGE} (--stage-only)"
  else
    if ! command -v dpkg-deb >/dev/null 2>&1; then
      echo "Error: dpkg-deb not found (install dpkg or pass --no-deb / --stage-only)." >&2
      exit 1
    fi
    if dpkg-deb --help 2>&1 | grep -q -- '--root-owner-group'; then
      dpkg-deb --root-owner-group --build "$DEB_STAGE" "$DEB_PATH"
    else
      dpkg-deb --build "$DEB_STAGE" "$DEB_PATH"
    fi
    sha256_file "$OUT_DIR" "$DEB_NAME"
    echo "  OK: ${DEB_PATH}"
  fi
fi

# ---------------------------------------------------------------------------
# 4. Optional AppImage (`AfterTalk-<version>-linux-<arch>.AppImage`)
# ---------------------------------------------------------------------------
APPIMAGETOOL_BIN="${APPIMAGETOOL:-$(command -v appimagetool 2>/dev/null || true)}"
APPIMAGE_NAME="AfterTalk-${VERSION}-linux-${ARCH}.AppImage"
APPIMAGE_PATH="${OUT_DIR}/${APPIMAGE_NAME}"

if [[ "$STAGE_ONLY" == "0" && "$BUILD_APPIMAGE" != "no" ]]; then
  if [[ -n "$APPIMAGETOOL_BIN" && -x "$APPIMAGETOOL_BIN" ]]; then
    echo "==> Packaging AppImage ${APPIMAGE_NAME}..."
    APPDIR="${WORK_DIR}/AfterTalk.AppDir"
    rm -rf "$APPDIR"
    mkdir -p "${APPDIR}/usr/lib"
    install_fhs_payload "${APPDIR}/usr"

    cp "${APPDIR}/usr/share/applications/aftertalk.desktop" "${APPDIR}/aftertalk.desktop"
    cp "${ICONS_SRC}/256x256/apps/aftertalk.png" "${APPDIR}/aftertalk.png"
    cp "${ICONS_SRC}/256x256/apps/aftertalk.png" "${APPDIR}/.DirIcon"

    # Bundle libSDL3.so.0 if built/installed on the host so AppImage works on older distros
    for sdl_candidate in \
      /usr/local/lib/libSDL3.so.0 \
      /usr/lib/libSDL3.so.0 \
      /usr/lib/x86_64-linux-gnu/libSDL3.so.0 \
      /usr/lib/aarch64-linux-gnu/libSDL3.so.0; do
      if [[ -f "$sdl_candidate" ]]; then
        cp -L "$sdl_candidate" "${APPDIR}/usr/lib/libSDL3.so.0"
        break
      fi
    done

    cat > "${APPDIR}/AppRun" <<'EOF'
#!/bin/sh
set -eu
HERE="$(dirname "$(readlink -f "$0")")"
export PATH="${HERE}/usr/bin:${PATH}"
export XDG_DATA_DIRS="${HERE}/usr/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
export LD_LIBRARY_PATH="${HERE}/usr/lib${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}"

if [ "${1:-}" = "--cli" ]; then
  shift
  exec "${HERE}/usr/bin/aft" "$@"
fi

case "$(basename "${ARGV0:-$0}")" in
  aft)
    exec "${HERE}/usr/bin/aft" "$@"
    ;;
  *)
    exec "${HERE}/usr/bin/AfterTalkGUI" "$@"
    ;;
esac
EOF
    chmod 755 "${APPDIR}/AppRun"

    ARCH="$ARCH" "$APPIMAGETOOL_BIN" --no-appstream "$APPDIR" "$APPIMAGE_PATH"
    chmod 755 "$APPIMAGE_PATH"
    sha256_file "$OUT_DIR" "$APPIMAGE_NAME"
    echo "  OK: ${APPIMAGE_PATH}"
  elif [[ "$BUILD_APPIMAGE" == "yes" ]]; then
    echo "Error: --appimage requested, but appimagetool was not found on PATH (or APPIMAGETOOL)." >&2
    exit 1
  else
    echo "==> Skipping optional AppImage (appimagetool not installed)."
  fi
fi

echo "==> Linux packaging complete (${ARCH}):"
ls -lh "$OUT_DIR"
