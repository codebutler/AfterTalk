#!/usr/bin/env bash
#
# validate-packaging.sh — Validates Arch Linux / Omarchy packaging artifacts:
#   1. bash -n syntax check on PKGBUILD, PKGBUILD-bin, and aftertalk.install
#   2. Required PKGBUILD metadata (arch, depends, optdepends, install, source_*)
#   3. Freedesktop .desktop key validation (plus desktop-file-validate if available)
#   4. Hicolor PNG icon presence and IHDR dimension verification

set -euo pipefail

ARCH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "==> Checking bash syntax for Arch packaging files..."
for script in PKGBUILD PKGBUILD-bin aftertalk.install; do
  bash -n "${ARCH_DIR}/${script}"
  echo "  OK: bash -n ${script}"
done

echo "==> Verifying PKGBUILD & PKGBUILD-bin required fields..."
python3 - "${ARCH_DIR}" <<'PY'
import os, struct, sys

arch_dir = sys.argv[1]
errors = []

def check_contains(filename, needles):
    path = os.path.join(arch_dir, filename)
    text = open(path, "r", encoding="utf-8").read()
    for needle in needles:
        if needle not in text:
            errors.append(f"{filename}: missing expected entry {needle!r}")

check_contains("PKGBUILD", [
    "pkgname=aftertalk",
    "arch=('x86_64' 'aarch64')",
    "'sdl3'",
    "'libgl'",
    "'libpng'",
    "'fuse3'",
    "ghostscript:",
    "cups:",
    "install=aftertalk.install",
    "/usr/bin/aft",
    "/usr/bin/AfterTalkGUI",
    "/usr/share/applications/aftertalk.desktop",
    "/usr/share/icons/hicolor/",
])

check_contains("PKGBUILD-bin", [
    "pkgname=aftertalk-bin",
    "arch=('x86_64' 'aarch64')",
    "source_x86_64=",
    "source_aarch64=",
    "'sdl3'",
    "'libgl'",
    "'libpng'",
    "'fuse3'",
    "ghostscript:",
    "cups:",
    "install=aftertalk.install",
])

check_contains("aftertalk.install", [
    "post_install()",
    "post_upgrade()",
    "cap_net_raw,cap_net_bind_service=p",
    "/usr/bin/aft",
    "/usr/bin/AfterTalkGUI",
    "|| true",
])

# Validate aftertalk.desktop key-value structure (freedesktop Desktop Entry Spec)
desktop_path = os.path.join(arch_dir, "aftertalk.desktop")
desktop_lines = open(desktop_path, "r", encoding="utf-8").read().splitlines()
in_entry = False
entries = {}
for raw in desktop_lines:
    line = raw.strip()
    if not line or line.startswith("#"):
        continue
    if line.startswith("[") and line.endswith("]"):
        in_entry = (line == "[Desktop Entry]")
        continue
    if in_entry and "=" in line:
        k, v = line.split("=", 1)
        entries[k.strip()] = v.strip()

expected_desktop = {
    "Type": "Application",
    "Name": "AfterTalk",
    "Exec": "AfterTalkGUI",
    "Icon": "aftertalk",
    "Terminal": "false",
    "Categories": "Network;FileTransfer;Utility;",
    "StartupWMClass": "AfterTalkGUI",
}
for k, expected in expected_desktop.items():
    actual = entries.get(k)
    if actual != expected:
        errors.append(f"aftertalk.desktop: expected {k}={expected!r}, got {actual!r}")

# Validate hicolor PNG icons exist and match their declared sizes
for size in (16, 32, 128, 256, 512):
    icon_path = os.path.join(arch_dir, "icons", "hicolor", f"{size}x{size}", "apps", "aftertalk.png")
    if not os.path.isfile(icon_path):
        errors.append(f"Missing icon: {icon_path}")
        continue
    with open(icon_path, "rb") as f:
        header = f.read(24)
    if len(header) < 24 or header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
        errors.append(f"Invalid PNG header: {icon_path}")
        continue
    w, h = struct.unpack(">II", header[16:24])
    if (w, h) != (size, size):
        errors.append(f"Icon {icon_path} has dimensions {w}x{h}, expected {size}x{size}")

if errors:
    for err in errors:
        print(f"FAIL: {err}", file=sys.stderr)
    sys.exit(1)

print("  OK: PKGBUILD, PKGBUILD-bin, aftertalk.install, aftertalk.desktop, and hicolor icons verified.")
PY

if command -v desktop-file-validate >/dev/null 2>&1; then
  echo "==> Running desktop-file-validate..."
  desktop-file-validate "${ARCH_DIR}/aftertalk.desktop"
  echo "  OK: desktop-file-validate passed"
fi

echo "==> All Arch Linux / Omarchy packaging checks passed!"
