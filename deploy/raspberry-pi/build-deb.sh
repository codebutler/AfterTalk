#!/usr/bin/env bash
# build-deb.sh — Build an `aftertalk-daemon` Debian/Raspberry Pi OS .deb package
#
# Usage:
#   ./deploy/raspberry-pi/build-deb.sh <path-to-aft-binary> <version> [arch] [out-dir]
# Example:
#   swift build -c release --static-swift-stdlib --product aft
#   ./deploy/raspberry-pi/build-deb.sh .build/release/aft 1.0.0 arm64 dist/

set -euo pipefail

if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <path-to-aft-binary> <version> [arch=arm64] [out-dir=dist]" >&2
  exit 2
fi

AFT_BIN="$1"
VERSION="$2"
ARCH="${3:-arm64}"
OUT_DIR="${4:-dist}"

if [[ ! -f "$AFT_BIN" ]]; then
  echo "Error: aft binary not found at '$AFT_BIN'" >&2
  exit 1
fi

# A normal build needs the Swift libraries, which Debian does not have.
if grep -aq 'libswiftCore\.so' "$AFT_BIN"; then
  echo "Error: '$AFT_BIN' needs the Swift libraries. Build it with:" >&2
  echo "  swift build -c release --product aft --static-swift-stdlib" >&2
  exit 1
fi

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

PKG_ROOT="$STAGE/aftertalk-daemon_${VERSION}_${ARCH}"
mkdir -p \
  "$PKG_ROOT/DEBIAN" \
  "$PKG_ROOT/usr/bin" \
  "$PKG_ROOT/usr/share/aftertalk" \
  "$PKG_ROOT/lib/systemd/system" \
  "$PKG_ROOT/etc/aftertalk" \
  "$OUT_DIR"

install -m 0755 "$AFT_BIN" "$PKG_ROOT/usr/bin/aft"
# For `aft --version` and `aft update`
cat > "$PKG_ROOT/usr/share/aftertalk/build-info.json" <<EOF
{
  "version": "${VERSION}",
  "channel": "debian-apt",
  "package": "aftertalk-daemon"
}
EOF
chmod 0644 "$PKG_ROOT/usr/share/aftertalk/build-info.json"
# The template is for a manual installation in /usr/local; the package installs to /usr/bin.
UNIT="$PKG_ROOT/lib/systemd/system/aftertalk-daemon.service"
sed 's|^ExecStart=/usr/local/bin/aft |ExecStart=/usr/bin/aft |' \
  "$(dirname "$0")/../systemd/aftertalk-daemon.service" > "$UNIT"
chmod 0644 "$UNIT"
if ! grep -q '^ExecStart=/usr/bin/aft ' "$UNIT"; then
  echo "Error: the systemd unit does not start /usr/bin/aft" >&2
  exit 1
fi

cat > "$PKG_ROOT/DEBIAN/control" <<EOF
Package: aftertalk-daemon
Version: ${VERSION}
Section: net
Priority: optional
Architecture: ${ARCH}
Maintainer: AfterTalk Maintainers <aftertalk@codebutler.com>
Depends: libc6 (>= 2.36), libcurl4, libstdc++6, libgcc-s1
Recommends: ghostscript, cups-client
Conflicts: aftertalk-cli, aftertalk
Replaces: aftertalk-cli, aftertalk
Provides: aftertalk-cli
Description: AfterTalk headless Classic Mac and AppleTalk daemon
 Supervises AFP File Sharing, AppleTalk routing, PAP/AirPrint printing,
 Retro Proxy, NetBoot, MacIP, ARAP, and encrypted P2P/WSS remote control
 on headless Linux and Raspberry Pi appliances.
EOF

cat > "$PKG_ROOT/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if ! id -u aftertalk >/dev/null 2>&1; then
  getent group aftertalk >/dev/null || groupadd --system aftertalk
  useradd --system --gid aftertalk --home-dir /var/lib/aftertalk --create-home --shell /usr/sbin/nologin aftertalk
fi
mkdir -p /etc/aftertalk /var/lib/aftertalk /run/aftertalk
chown -R aftertalk:aftertalk /etc/aftertalk /var/lib/aftertalk /run/aftertalk
chmod 0750 /etc/aftertalk
if [ ! -f /etc/aftertalk/daemon.json ]; then
  su -s /bin/sh aftertalk -c "/usr/bin/aft daemon init --config /etc/aftertalk/daemon.json" || true
fi
# On for a new installation. Later it stays as the administrator left it: deb-systemd-helper remembers that.
if deb-systemd-helper --quiet was-enabled aftertalk-daemon.service; then
  deb-systemd-helper enable aftertalk-daemon.service >/dev/null || true
else
  deb-systemd-helper update-state aftertalk-daemon.service >/dev/null || true
fi
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  systemctl daemon-reload || true
  # After an upgrade ($2 is the version before), the old program is still running. Respects a policy-rc.d.
  if [ -n "$2" ]; then action=restart; else action=start; fi
  deb-systemd-invoke "$action" aftertalk-daemon.service || true
fi
exit 0
EOF
chmod 0755 "$PKG_ROOT/DEBIAN/postinst"

cat > "$PKG_ROOT/DEBIAN/prerm" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = remove ] && command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  deb-systemd-invoke stop aftertalk-daemon.service || true
fi
exit 0
EOF
chmod 0755 "$PKG_ROOT/DEBIAN/prerm"

cat > "$PKG_ROOT/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = purge ] && command -v deb-systemd-helper >/dev/null 2>&1; then
  deb-systemd-helper purge aftertalk-daemon.service >/dev/null || true
fi
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
  systemctl daemon-reload || true
fi
exit 0
EOF
chmod 0755 "$PKG_ROOT/DEBIAN/postrm"

OUT_DEB="${OUT_DIR}/aftertalk-daemon_${VERSION}_${ARCH}.deb"
dpkg-deb --build --root-owner-group "$PKG_ROOT" "$OUT_DEB"
echo "Built $OUT_DEB"
