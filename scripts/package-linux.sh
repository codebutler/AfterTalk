#!/usr/bin/env bash
#
# package-linux.sh — Build and package AfterTalk for Linux (x86_64 & aarch64):
#   1. Desktop tarball:      AfterTalk-<version>-linux-<arch>.tar.gz (matches packaging/arch/PKGBUILD-bin)
#   2. Desktop Debian pkg:   aftertalk_<version>_<amd64|arm64>.deb (via dpkg-deb)
#   3. Headless CLI tarball: AfterTalk-CLI-<version>-linux-<arch>.tar.gz
#   4. Headless CLI .deb:    aftertalk-cli_<version>_<amd64|arm64>.deb (zero GUI deps)
#   5. Optional AppImage:    AfterTalk-<version>-linux-<arch>.AppImage (if appimagetool is available)
#
# Release binaries are built with `--static-swift-stdlib` by default so they run on
# fresh Raspberry Pi OS, Debian, Ubuntu, and Arch machines without Swift installed.
#
# Usage:
#   ./scripts/package-linux.sh [options]
#
# Options:
#   --version <ver>         Release version (e.g. 1.0.0 or v1.0.0; default: git tag or 1.0.0)
#   --arch <arch>           Target architecture: x86_64 or aarch64 (default: uname -m)
#   --out-dir <dir>         Output directory (default: dist)
#   --bin-dir <dir>         Prebuilt binary directory containing aft (and AfterTalkGUI + resources)
#   --cli-only              Build/package only headless CLI artifacts (aftertalk-cli .deb + CLI tarball)
#   --static-swift-stdlib   Statically link Swift stdlib & Foundation (default)
#   --dynamic-swift-stdlib  Dynamically link Swift stdlib (debugging opt-out only)
#   --skip-build            Skip `swift build -c release` (use --bin-dir or existing .build/release)
#   --stage-only            Stage tarball & .deb control/postinst trees without running dpkg-deb or AppImage
#   --stage-dir <dir>       Preserve staged packaging trees in <dir> (implies inspecting staged .deb/tar layout)
#   --debug-symbols-dir <d> Extract split DWARF debug symbols into <d> and strip shipped ELF binaries
#   --no-tar                Skip .tar.gz generation
#   --no-deb                Skip .deb generation
#   --no-appimage           Skip optional AppImage generation
#   --appimage              Require AppImage generation (fail if appimagetool is missing)
#                           (APPIMAGETOOL and APPIMAGE_RUNTIME_FILE name a tool and runtime to use)
#   --help                  Show this help message

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION=""
ARCH="$(uname -m)"
OUT_DIR="${ROOT_DIR}/dist"
BIN_DIR=""
CLI_ONLY=0
STATIC_SWIFT_STDLIB=1
SKIP_BUILD=0
STAGE_ONLY=0
KEEP_STAGE_DIR=""
DEBUG_SYMBOLS_DIR=""
BUILD_TAR=1
BUILD_DEB=1
BUILD_APPIMAGE="auto"

usage() {
  sed -n '3,32p' "$0" | sed 's/^# \{0,1\}//'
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
    --cli-only)
      CLI_ONLY=1
      shift
      ;;
    --static-swift-stdlib)
      STATIC_SWIFT_STDLIB=1
      shift
      ;;
    --dynamic-swift-stdlib)
      STATIC_SWIFT_STDLIB=0
      shift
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
    --debug-symbols-dir)
      DEBUG_SYMBOLS_DIR="$2"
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
# GitHub renames release files that have a '~' in their name, and links and checksums keep the old one.
DEB_FILE_VERSION="${DEB_VERSION//\~/-}"

DESKTOP_SRC="${ROOT_DIR}/packaging/arch/aftertalk.desktop"
ICONS_SRC="${ROOT_DIR}/packaging/arch/icons/hicolor"
LICENSE_SRC="${ROOT_DIR}/LICENSE"
README_SRC="${ROOT_DIR}/README.md"

REQ_ASSETS=("$LICENSE_SRC" "$README_SRC")
if [[ "$CLI_ONLY" == "0" ]]; then
  REQ_ASSETS+=("$DESKTOP_SRC" "$ICONS_SRC")
fi

for req in "${REQ_ASSETS[@]}"; do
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

is_elf_binary() {
  local magic
  magic="$(od -An -N4 -tx1 "$1" 2>/dev/null | tr -d ' \n' || true)"
  [[ "$magic" == "7f454c46" ]]
}

# Verify shared library linkage on real Linux ELF binaries:
#   - Rejects any unresolved ("not found") shared libraries
#   - With --static-swift-stdlib (default), rejects dynamic libswift* / libFoundation* deps
#   - For the headless `aft` CLI, rejects any accidental GUI shared library deps
verify_elf_runtime_deps() {
  local bin_path="$1"
  local bin_role="$2" # "cli" or "gui"

  if ! is_elf_binary "$bin_path"; then
    return 0
  fi
  if ! command -v ldd >/dev/null 2>&1; then
    return 0
  fi

  local ldd_out
  ldd_out="$(ldd "$bin_path" 2>&1)"
  echo "==> Runtime shared libraries for $(basename "$bin_path") (${bin_role}):"
  printf '%s\n' "$ldd_out"

  if printf '%s\n' "$ldd_out" | grep -Fq "not found"; then
    echo "Error: Unresolved shared library dependency detected in ${bin_path}!" >&2
    exit 1
  fi

  if [[ "$STATIC_SWIFT_STDLIB" == "1" ]]; then
    if printf '%s\n' "$ldd_out" | grep -Eq 'libswift[^[:space:]]*\.so|libFoundation[^[:space:]]*\.so'; then
      echo "Error: ${bin_path} still dynamically links Swift/Foundation runtime libraries despite --static-swift-stdlib!" >&2
      exit 1
    fi
  fi

  if [[ "$bin_role" == "cli" ]]; then
    if printf '%s\n' "$ldd_out" | grep -Eq 'libSDL3|libGL\.so|libOpenGL\.so|libEGL\.so|libGLES|libpng'; then
      echo "Error: Headless CLI binary ${bin_path} unexpectedly links a GUI library!" >&2
      exit 1
    fi
  fi
}

build_deb_package() {
  local stage_dir="$1"
  local deb_path="$2"
  local deb_name="$3"

  if [[ "$STAGE_ONLY" == "1" ]]; then
    echo "  OK: Staged .deb tree at ${stage_dir} (--stage-only)"
    return 0
  fi

  if ! command -v dpkg-deb >/dev/null 2>&1; then
    echo "Error: dpkg-deb not found (install dpkg or pass --no-deb / --stage-only)." >&2
    exit 1
  fi

  if dpkg-deb --help 2>&1 | grep -q -- '--root-owner-group'; then
    dpkg-deb --root-owner-group --build "$stage_dir" "$deb_path"
  else
    dpkg-deb --build "$stage_dir" "$deb_path"
  fi
  sha256_file "$OUT_DIR" "$deb_name"
  echo "  OK: ${deb_path}"
}

# ---------------------------------------------------------------------------
# 1. Build Release binaries (`aft`, plus `AfterTalkGUI` unless --cli-only)
# ---------------------------------------------------------------------------
SWIFT_BUILD_FLAGS=(-c release)
if [[ -n "$DEBUG_SYMBOLS_DIR" ]]; then
  # Emit DWARF debug info so split .debug files can be extracted for release symbolication
  # before stripping the shipped binaries.
  SWIFT_BUILD_FLAGS+=(-Xswiftc -g)
fi
# Where the .deb puts libSDL3, which most Debian and Ubuntu versions lack. The path must be a fixed one:
# AfterTalkGUI has file capabilities, so the loader ignores LD_LIBRARY_PATH and $ORIGIN (ld.so(8)).
PRIVATE_LIB_DIR="/usr/lib/aftertalk"
SWIFT_GUI_EXTRA_FLAGS=(-Xlinker -rpath -Xlinker "$PRIVATE_LIB_DIR")
if [[ "$STATIC_SWIFT_STDLIB" == "1" ]]; then
  SWIFT_BUILD_FLAGS+=(--static-swift-stdlib)
  # Swift 6.2 on Linux ships C++ interop static archives (`libswiftCxx.a` and
  # `libswiftCxxStdlib.a`) under `lib/swift/linux/` rather than `lib/swift_static/linux/`.
  # Expose ONLY those `.a` archives in an isolated search dir so `--static-swift-stdlib`
  # links AfterTalkGUI cleanly without picking up any dynamic `libswift*.so`.
  if [[ "$CLI_ONLY" == "0" && "$SKIP_BUILD" == "0" ]] && command -v swift >/dev/null 2>&1; then
    SWIFT_BIN="$(command -v swift)"
    SWIFT_BIN="$(readlink -f "$SWIFT_BIN" 2>/dev/null || printf '%s' "$SWIFT_BIN")"
    SWIFT_ROOT="$(cd "$(dirname "$SWIFT_BIN")/.." && pwd)"
    SWIFT_LIB_LINUX="${SWIFT_ROOT}/lib/swift/linux"
    if [[ -f "${SWIFT_LIB_LINUX}/libswiftCxx.a" && ! -f "${SWIFT_ROOT}/lib/swift_static/linux/libswiftCxx.a" ]]; then
      CXX_STATIC_DIR="${WORK_DIR}/swift-cxx-static"
      mkdir -p "$CXX_STATIC_DIR"
      ln -sf "${SWIFT_LIB_LINUX}/libswiftCxx.a" "${CXX_STATIC_DIR}/libswiftCxx.a"
      if [[ -f "${SWIFT_LIB_LINUX}/libswiftCxxStdlib.a" ]]; then
        ln -sf "${SWIFT_LIB_LINUX}/libswiftCxxStdlib.a" "${CXX_STATIC_DIR}/libswiftCxxStdlib.a"
      fi
      SWIFT_GUI_EXTRA_FLAGS+=(-Xlinker "-L${CXX_STATIC_DIR}")
    fi
  fi
fi

if [[ "$SKIP_BUILD" == "0" ]]; then
  if [[ "$CLI_ONLY" == "1" ]]; then
    echo "==> Building Release aft (headless CLI) for Linux (${ARCH}, static_stdlib=${STATIC_SWIFT_STDLIB})..."
    export AFTERTALK_ENABLE_LINUX_GUI=0
    (cd "$ROOT_DIR" && swift build "${SWIFT_BUILD_FLAGS[@]}" --product aft)
    if [[ -z "$BIN_DIR" ]]; then
      BIN_DIR="$(cd "$ROOT_DIR" && AFTERTALK_ENABLE_LINUX_GUI=0 swift build "${SWIFT_BUILD_FLAGS[@]}" --show-bin-path)"
    fi
  else
    echo "==> Building Release aft and AfterTalkGUI for Linux (${ARCH}, static_stdlib=${STATIC_SWIFT_STDLIB})..."
    export AFTERTALK_ENABLE_LINUX_GUI=1
    (cd "$ROOT_DIR" && swift build "${SWIFT_BUILD_FLAGS[@]}" --product aft)
    (cd "$ROOT_DIR" && swift build "${SWIFT_BUILD_FLAGS[@]}" "${SWIFT_GUI_EXTRA_FLAGS[@]}" --product AfterTalkGUI)
    if [[ -z "$BIN_DIR" ]]; then
      BIN_DIR="$(cd "$ROOT_DIR" && AFTERTALK_ENABLE_LINUX_GUI=1 swift build "${SWIFT_BUILD_FLAGS[@]}" --show-bin-path)"
    fi
  fi
else
  if [[ -z "$BIN_DIR" ]]; then
    if [[ "$CLI_ONLY" == "1" ]]; then
      BIN_DIR="$(cd "$ROOT_DIR" && AFTERTALK_ENABLE_LINUX_GUI=0 swift build "${SWIFT_BUILD_FLAGS[@]}" --show-bin-path)"
    else
      BIN_DIR="$(cd "$ROOT_DIR" && AFTERTALK_ENABLE_LINUX_GUI=1 swift build "${SWIFT_BUILD_FLAGS[@]}" --show-bin-path)"
    fi
  fi
fi

AFT_BIN="${BIN_DIR}/aft"
GUI_BIN="${BIN_DIR}/AfterTalkGUI"
# Swift 6.2 (native build system) emits `*.resources`; Swift 6.4+ (`swiftbuild`) emits `*.bundle`.
if [[ -d "${BIN_DIR}/AfterTalk_AfterTalkGUI.resources" ]]; then
  GUI_RES="${BIN_DIR}/AfterTalk_AfterTalkGUI.resources"
elif [[ -d "${BIN_DIR}/AfterTalk_AfterTalkGUI.bundle" ]]; then
  GUI_RES="${BIN_DIR}/AfterTalk_AfterTalkGUI.bundle"
else
  GUI_RES="${BIN_DIR}/AfterTalk_AfterTalkGUI.resources"
fi

if [[ ! -f "$AFT_BIN" ]]; then
  echo "Error: Expected binary not found: $AFT_BIN" >&2
  exit 1
fi
verify_elf_runtime_deps "$AFT_BIN" "cli"

if [[ "$CLI_ONLY" == "0" ]]; then
  if [[ ! -f "$GUI_BIN" ]]; then
    echo "Error: Expected binary not found: $GUI_BIN" >&2
    exit 1
  fi
  if [[ ! -d "$GUI_RES" ]]; then
    echo "Error: Expected SwiftPM resource bundle not found: $GUI_RES" >&2
    exit 1
  fi
  verify_elf_runtime_deps "$GUI_BIN" "gui"
fi

# Extract split debug symbols when --debug-symbols-dir is requested, then strip
# staged copies so shipped packages remain small while DWARF symbols stay uploadable.
if [[ -n "$DEBUG_SYMBOLS_DIR" ]]; then
  mkdir -p "$DEBUG_SYMBOLS_DIR"
  DEBUG_SYMBOLS_DIR="$(cd "$DEBUG_SYMBOLS_DIR" && pwd)"
  STRIPPED_BIN_DIR="${WORK_DIR}/stripped-bins"
  mkdir -p "$STRIPPED_BIN_DIR"

  extract_split_symbols() {
    local src_bin="$1"
    local name="$2"
    local dst_bin="${STRIPPED_BIN_DIR}/${name}"
    local sym_file="${DEBUG_SYMBOLS_DIR}/${name}-${ARCH}.debug"
    cp "$src_bin" "$dst_bin"
    chmod 755 "$dst_bin"
    if is_elf_binary "$dst_bin" && command -v objcopy >/dev/null 2>&1; then
      echo "==> Extracting split debug symbols for ${name} (${ARCH})..."
      objcopy --only-keep-debug "$dst_bin" "$sym_file"
      chmod 644 "$sym_file"
      objcopy --strip-debug "$dst_bin"
      objcopy --add-gnu-debuglink="$sym_file" "$dst_bin" 2>/dev/null || true
    fi
  }

  extract_split_symbols "$AFT_BIN" "aft"
  AFT_BIN="${STRIPPED_BIN_DIR}/aft"
  if [[ "$CLI_ONLY" == "0" ]]; then
    extract_split_symbols "$GUI_BIN" "AfterTalkGUI"
    GUI_BIN="${STRIPPED_BIN_DIR}/AfterTalkGUI"
  fi
fi

# Helper: write channel & version metadata read by `AfterTalkVersionResolver` and `InstallChannelDetector`
write_build_info() {
  local prefix="$1"
  local channel="$2"
  local package="${3:-}" # Debian package name, so that `aft update` offers the right .deb
  local package_line=""
  if [[ -n "$package" ]]; then
    package_line=$',\n  "package": "'"${package}"'"'
  fi
  mkdir -p "${prefix}/share/aftertalk"
  cat > "${prefix}/share/aftertalk/build-info.json" <<EOF
{
  "version": "${VERSION}",
  "channel": "${channel}"${package_line}
}
EOF
  chmod 644 "${prefix}/share/aftertalk/build-info.json"
}
# Helper: populate standard FHS layout for the full desktop package under a prefix directory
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

# Helper: copy the libSDL3 that AfterTalkGUI was linked with into a directory
install_sdl3() {
  local lib_dir="$1"
  local sdl3
  if ! is_elf_binary "$GUI_BIN" || ! command -v ldd >/dev/null 2>&1; then
    return 0
  fi
  sdl3="$(ldd "$GUI_BIN" | awk '$1 == "libSDL3.so.0" { print $3 }')"
  if [[ ! -f "$sdl3" ]]; then
    echo "Error: libSDL3.so.0, which AfterTalkGUI needs, was not found." >&2
    exit 1
  fi
  mkdir -p "$lib_dir"
  install -m 644 "$sdl3" "${lib_dir}/libSDL3.so.0"
}

# Helper: populate minimal FHS layout for the headless CLI package (zero GUI assets)
install_cli_payload() {
  local prefix="$1"
  mkdir -p "${prefix}/bin"
  install -m 755 "$AFT_BIN" "${prefix}/bin/aft"
}

# ---------------------------------------------------------------------------
# 2. Desktop .tar.gz (`AfterTalk-<version>-linux-<arch>.tar.gz`)
#    Matches packaging/arch/PKGBUILD-bin seamlessly.
# ---------------------------------------------------------------------------
if [[ "$CLI_ONLY" == "0" && "$BUILD_TAR" == "1" ]]; then
  TAR_ROOT_NAME="AfterTalk-${VERSION}-linux-${ARCH}"
  TAR_STAGE="${WORK_DIR}/tar/${TAR_ROOT_NAME}"
  TAR_NAME="${TAR_ROOT_NAME}.tar.gz"
  TAR_PATH="${OUT_DIR}/${TAR_NAME}"

  echo "==> Packaging ${TAR_NAME}..."
  rm -rf "$TAR_STAGE"
  mkdir -p "$TAR_STAGE"
  install_fhs_payload "$TAR_STAGE"
  write_build_info "$TAR_STAGE" "source-build"
  install -m 644 "$README_SRC" "${TAR_STAGE}/README.md"
  install -m 644 "$LICENSE_SRC" "${TAR_STAGE}/LICENSE"

  tar -czf "$TAR_PATH" -C "${WORK_DIR}/tar" "$TAR_ROOT_NAME"
  sha256_file "$OUT_DIR" "$TAR_NAME"
  echo "  OK: ${TAR_PATH}"
fi

# ---------------------------------------------------------------------------
# 3. Headless CLI .tar.gz (`AfterTalk-CLI-<version>-linux-<arch>.tar.gz`)
# ---------------------------------------------------------------------------
if [[ "$BUILD_TAR" == "1" ]]; then
  CLI_TAR_ROOT_NAME="AfterTalk-CLI-${VERSION}-linux-${ARCH}"
  CLI_TAR_STAGE="${WORK_DIR}/tar-cli/${CLI_TAR_ROOT_NAME}"
  CLI_TAR_NAME="${CLI_TAR_ROOT_NAME}.tar.gz"
  CLI_TAR_PATH="${OUT_DIR}/${CLI_TAR_NAME}"

  echo "==> Packaging ${CLI_TAR_NAME}..."
  rm -rf "$CLI_TAR_STAGE"
  mkdir -p "$CLI_TAR_STAGE"
  install_cli_payload "$CLI_TAR_STAGE"
  write_build_info "$CLI_TAR_STAGE" "source-build"
  install -m 644 "$README_SRC" "${CLI_TAR_STAGE}/README.md"
  install -m 644 "$LICENSE_SRC" "${CLI_TAR_STAGE}/LICENSE"

  tar -czf "$CLI_TAR_PATH" -C "${WORK_DIR}/tar-cli" "$CLI_TAR_ROOT_NAME"
  sha256_file "$OUT_DIR" "$CLI_TAR_NAME"
  echo "  OK: ${CLI_TAR_PATH}"
fi

# ---------------------------------------------------------------------------
# 4. Desktop Debian .deb (`aftertalk_<version>_<amd64|arm64>.deb`)
# ---------------------------------------------------------------------------
if [[ "$CLI_ONLY" == "0" && "$BUILD_DEB" == "1" ]]; then
  DEB_STAGE="${WORK_DIR}/deb"
  DEB_NAME="aftertalk_${DEB_FILE_VERSION}_${DEB_ARCH}.deb"
  DEB_PATH="${OUT_DIR}/${DEB_NAME}"

  echo "==> Staging Debian package ${DEB_NAME}..."
  rm -rf "$DEB_STAGE"
  mkdir -p "${DEB_STAGE}/DEBIAN" "${DEB_STAGE}/usr/share/doc/aftertalk"
  install_fhs_payload "${DEB_STAGE}/usr"
  install_sdl3 "${DEB_STAGE}${PRIVATE_LIB_DIR}"
  if [[ -d "${DEB_STAGE}${PRIVATE_LIB_DIR}" ]] && ! readelf -d "$GUI_BIN" | grep -Fq "$PRIVATE_LIB_DIR"; then
    echo "Error: ${GUI_BIN} does not look for libraries in ${PRIVATE_LIB_DIR}. Build it with this script." >&2
    exit 1
  fi
  write_build_info "${DEB_STAGE}/usr" "debian-apt" "aftertalk"
  install -m 644 "$README_SRC" "${DEB_STAGE}/usr/share/doc/aftertalk/README.md"
  install -m 644 "$LICENSE_SRC" "${DEB_STAGE}/usr/share/doc/aftertalk/copyright"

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
Depends: libc6 (>= 2.36), libcurl4, libstdc++6, libgcc-s1, libcap2-bin, libgl1, libpng16-16t64 | libpng16-16, fuse3
Recommends: libwayland-client0, libwayland-cursor0, libwayland-egl1, libxkbcommon0, libx11-6, libxcursor1, libxi6, libxrandr2, libegl1, libgles2, ghostscript, cups-client, xdg-utils, zenity, libnotify-bin
Conflicts: aftertalk-cli
Replaces: aftertalk-cli
Description: Classic Mac OS AppleTalk, AFP, and PAP toolkit
 AfterTalk connects modern Linux and macOS systems to vintage Macs running
 Classic Mac OS (System 7, 8, or 9) via AFP, AppleTalk, and PAP protocols.
 Includes both the AfterTalk Platinum Finder/Chooser desktop app and CLI (aft),
 plus FUSE 3 volume mounting and rootless native EtherTalk capabilities.
EOF
  chmod 644 "${DEB_STAGE}/DEBIAN/control"

  cat > "${DEB_STAGE}/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e

case "$1" in
  configure)
    # Raw Ethernet frames and ports below 1024 are for members of the aftertalk group: the programs
    # check that before they use these capabilities (Sources/CLinuxCapabilities).
    if ! getent group aftertalk >/dev/null 2>&1; then
      groupadd --system aftertalk 2>/dev/null || true
    fi
    if command -v setcap >/dev/null 2>&1 \
        && setcap cap_net_raw,cap_net_bind_service=p /usr/bin/aft /usr/bin/AfterTalkGUI 2>/dev/null; then
      if [ -z "$2" ]; then
        echo "AfterTalk: to use EtherTalk and ports below 1024 without sudo, add yourself to the"
        echo "aftertalk group and log in again: sudo usermod -aG aftertalk <your user name>"
      fi
    fi
    if command -v gtk-update-icon-cache >/dev/null 2>&1; then
      gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor 2>/dev/null || true
    fi
    if command -v update-desktop-database >/dev/null 2>&1; then
      update-desktop-database -q /usr/share/applications 2>/dev/null || true
    fi
    # An installed daemon (deploy/raspberry-pi/install-pi-daemon.sh) goes on running the old program until
    # it is restarted. One that is stopped stays stopped.
    if [ -d /run/systemd/system ] && systemctl --quiet is-active aftertalk-daemon.service; then
      deb-systemd-invoke restart aftertalk-daemon.service || true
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

  build_deb_package "$DEB_STAGE" "$DEB_PATH" "$DEB_NAME"
fi

# ---------------------------------------------------------------------------
# 5. Headless CLI Debian .deb (`aftertalk-cli_<version>_<amd64|arm64>.deb`)
#    Zero GUI dependencies (no SDL3, OpenGL, or libpng).
# ---------------------------------------------------------------------------
if [[ "$BUILD_DEB" == "1" ]]; then
  CLI_DEB_STAGE="${WORK_DIR}/deb-cli"
  CLI_DEB_NAME="aftertalk-cli_${DEB_FILE_VERSION}_${DEB_ARCH}.deb"
  CLI_DEB_PATH="${OUT_DIR}/${CLI_DEB_NAME}"

  echo "==> Staging headless CLI Debian package ${CLI_DEB_NAME}..."
  rm -rf "$CLI_DEB_STAGE"
  mkdir -p "${CLI_DEB_STAGE}/DEBIAN" "${CLI_DEB_STAGE}/usr/share/doc/aftertalk-cli"
  install_cli_payload "${CLI_DEB_STAGE}/usr"
  write_build_info "${CLI_DEB_STAGE}/usr" "debian-apt" "aftertalk-cli"
  install -m 644 "$README_SRC" "${CLI_DEB_STAGE}/usr/share/doc/aftertalk-cli/README.md"
  install -m 644 "$LICENSE_SRC" "${CLI_DEB_STAGE}/usr/share/doc/aftertalk-cli/copyright"

  CLI_INSTALLED_SIZE_KB="$(du -sk "${CLI_DEB_STAGE}/usr" | awk '{print $1}')"

  cat > "${CLI_DEB_STAGE}/DEBIAN/control" <<EOF
Package: aftertalk-cli
Version: ${DEB_VERSION}
Section: net
Priority: optional
Architecture: ${DEB_ARCH}
Installed-Size: ${CLI_INSTALLED_SIZE_KB}
Maintainer: Eric Butler <eric@codebutler.com>
Homepage: https://github.com/codebutler/AfterTalk
Depends: libc6 (>= 2.36), libcurl4, libstdc++6, libgcc-s1, libcap2-bin
Recommends: fuse3, ghostscript, cups-client
Conflicts: aftertalk
Replaces: aftertalk
Description: Classic Mac OS AppleTalk, AFP, and PAP toolkit (headless CLI)
 AfterTalk connects modern Linux and macOS systems to vintage Macs running
 Classic Mac OS (System 7, 8, or 9) via AFP, AppleTalk, and PAP protocols.
 This headless package installs only the aft command-line tool with zero GUI
 dependencies, ideal for Raspberry Pi and headless Linux servers, with
 rootless native EtherTalk capabilities.
EOF
  chmod 644 "${CLI_DEB_STAGE}/DEBIAN/control"

  cat > "${CLI_DEB_STAGE}/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e

case "$1" in
  configure)
    # Raw Ethernet frames and ports below 1024 are for members of the aftertalk group: the programs
    # check that before they use these capabilities (Sources/CLinuxCapabilities).
    if ! getent group aftertalk >/dev/null 2>&1; then
      groupadd --system aftertalk 2>/dev/null || true
    fi
    if command -v setcap >/dev/null 2>&1 \
        && setcap cap_net_raw,cap_net_bind_service=p /usr/bin/aft 2>/dev/null; then
      if [ -z "$2" ]; then
        echo "AfterTalk: to use EtherTalk and ports below 1024 without sudo, add yourself to the"
        echo "aftertalk group and log in again: sudo usermod -aG aftertalk <your user name>"
      fi
    fi
    # An installed daemon (deploy/raspberry-pi/install-pi-daemon.sh) goes on running the old program until
    # it is restarted. One that is stopped stays stopped.
    if [ -d /run/systemd/system ] && systemctl --quiet is-active aftertalk-daemon.service; then
      deb-systemd-invoke restart aftertalk-daemon.service || true
    fi
    ;;
esac

exit 0
EOF
  chmod 755 "${CLI_DEB_STAGE}/DEBIAN/postinst"

  build_deb_package "$CLI_DEB_STAGE" "$CLI_DEB_PATH" "$CLI_DEB_NAME"
fi

# ---------------------------------------------------------------------------
# 6. Optional AppImage (`AfterTalk-<version>-linux-<arch>.AppImage`)
# ---------------------------------------------------------------------------
APPIMAGETOOL_BIN="${APPIMAGETOOL:-$(command -v appimagetool 2>/dev/null || true)}"
APPIMAGE_NAME="AfterTalk-${VERSION}-linux-${ARCH}.AppImage"
APPIMAGE_PATH="${OUT_DIR}/${APPIMAGE_NAME}"

if [[ "$CLI_ONLY" == "0" && "$STAGE_ONLY" == "0" && "$BUILD_APPIMAGE" != "no" ]]; then
  if [[ -n "$APPIMAGETOOL_BIN" && -x "$APPIMAGETOOL_BIN" ]]; then
    echo "==> Packaging AppImage ${APPIMAGE_NAME}..."
    APPDIR="${WORK_DIR}/AfterTalk.AppDir"
    rm -rf "$APPDIR"
    mkdir -p "${APPDIR}/usr/lib"
    install_fhs_payload "${APPDIR}/usr"
    write_build_info "${APPDIR}/usr" "linux-appimage"

    cp "${APPDIR}/usr/share/applications/aftertalk.desktop" "${APPDIR}/aftertalk.desktop"
    cp "${ICONS_SRC}/256x256/apps/aftertalk.png" "${APPDIR}/aftertalk.png"
    cp "${ICONS_SRC}/256x256/apps/aftertalk.png" "${APPDIR}/.DirIcon"

    install_sdl3 "${APPDIR}/usr/lib"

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

    APPIMAGE_UPDATE_INFO="gh-releases-zsync|codebutler|AfterTalk|latest|AfterTalk-*-linux-${ARCH}.AppImage.zsync"
    APPIMAGETOOL_ARGS=(--no-appstream)
    if [[ -n "${APPIMAGE_RUNTIME_FILE:-}" ]]; then
      APPIMAGETOOL_ARGS+=(--runtime-file "$APPIMAGE_RUNTIME_FILE")
    fi
    # appimagetool is an AppImage itself; extracting it also works in containers without FUSE.
    ARCH="$ARCH" APPIMAGE_EXTRACT_AND_RUN=1 "$APPIMAGETOOL_BIN" "${APPIMAGETOOL_ARGS[@]}" -u "$APPIMAGE_UPDATE_INFO" "$APPDIR" "$APPIMAGE_PATH"
    chmod 755 "$APPIMAGE_PATH"
    # appimagetool writes its own .zsync, without a full download address, into the current directory.
    rm -f "${APPIMAGE_NAME}.zsync"
    sha256_file "$OUT_DIR" "$APPIMAGE_NAME"
    # Generate .zsync delta metadata alongside the AppImage when zsyncmake is available.
    if [[ ! -f "${APPIMAGE_PATH}.zsync" ]] && command -v zsyncmake >/dev/null 2>&1; then
      zsyncmake \
        -u "https://github.com/codebutler/AfterTalk/releases/download/v${VERSION}/${APPIMAGE_NAME}" \
        -o "${APPIMAGE_PATH}.zsync" \
        "$APPIMAGE_PATH"
      echo "  OK: ${APPIMAGE_PATH}.zsync"
    fi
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
