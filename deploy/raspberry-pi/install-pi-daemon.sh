#!/usr/bin/env bash
# install-pi-daemon.sh — Turnkey headless Raspberry Pi OS installer for AfterTalk Daemon
#
# Sets up:
#   1. `aft` CLI binary via the official AfterTalk APT repository (or local binary)
#   2. Dedicated `aftertalk` system user and `/etc/aftertalk/daemon.json` + 0600 vault
#   3. `aftertalk-daemon.service` systemd unit enabled at boot
#   4. Prints a single-use `aftadmin1...` pairing key for the admin page or `aft daemon remote`
#
# Usage:
#   sudo ./deploy/raspberry-pi/install-pi-daemon.sh [--host-name "Studio Pi"] [--interface eth0] [--lan-port 8749]

set -euo pipefail

HOST_NAME="$(hostname -s 2>/dev/null || echo 'AfterTalk Pi')"
IFACE="eth0"
LAN_PORT=""
AFT_BIN=""
# Options that only a new daemon.json takes.
NEW_ONLY=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --host-name) HOST_NAME="$2"; NEW_ONLY+=("$1"); shift 2 ;;
    --interface) IFACE="$2"; NEW_ONLY+=("$1"); shift 2 ;;
    --lan-port)  LAN_PORT="$2"; shift 2 ;;
    --aft-bin)   AFT_BIN="$2"; shift 2 ;;
    -h|--help)
      sed -n '2,12p' "$0"
      exit 0
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

# The port becomes part of the systemd unit. 10# because a leading zero would mean octal.
if [[ -n "$LAN_PORT" ]]; then
  if [[ ! "$LAN_PORT" =~ ^[0-9]{1,5}$ ]] || (( 10#$LAN_PORT < 1 || 10#$LAN_PORT > 65535 )); then
    echo "--lan-port must be a port number from 1 to 65535." >&2
    exit 2
  fi
  LAN_PORT=$((10#$LAN_PORT))
fi

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Please run as root (sudo $0 ...)." >&2
  exit 1
fi

if [[ -n "$AFT_BIN" ]]; then
  install -m 0755 "$AFT_BIN" /usr/local/bin/aft
elif ! command -v aft >/dev/null 2>&1; then
  echo "Installing AfterTalk CLI from official repository..."
  curl -fsSL https://codebutler.github.io/AfterTalk/install.sh | sh -s -- --cli
fi

AFT_PATH="$(command -v aft)"
echo "Using aft binary: $AFT_PATH"

if ! id -u aftertalk >/dev/null 2>&1; then
  # The aft package may already have created the group.
  getent group aftertalk >/dev/null || groupadd --system aftertalk
  useradd --system --gid aftertalk --home-dir /var/lib/aftertalk --create-home --shell /usr/sbin/nologin aftertalk
fi

mkdir -p /etc/aftertalk /var/lib/aftertalk/shares /run/aftertalk
chown -R aftertalk:aftertalk /etc/aftertalk /var/lib/aftertalk /run/aftertalk
chmod 0750 /etc/aftertalk

NOT_APPLIED=""
if [[ -f /etc/aftertalk/daemon.json ]]; then
  NOT_APPLIED="${NEW_ONLY[*]-}"
else
  # runuser passes the arguments on as they are, without a shell.
  runuser -u aftertalk -- "$AFT_PATH" daemon init --config /etc/aftertalk/daemon.json \
    --host-name "$HOST_NAME" --interface "$IFACE"
fi

EXTRA_FLAGS=""
if [[ -n "$LAN_PORT" ]]; then
  EXTRA_FLAGS="--listen 0.0.0.0:${LAN_PORT} --tls-mode auto"
fi

cat > /etc/systemd/system/aftertalk-daemon.service <<EOF
[Unit]
Description=AfterTalk Headless Classic Mac & AppleTalk Daemon
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=aftertalk
Group=aftertalk
StateDirectory=aftertalk
RuntimeDirectory=aftertalk
ConfigurationDirectory=aftertalk
# For an aft without file capabilities. The packaged one has its own, which the aftertalk group may use.
AmbientCapabilities=CAP_NET_RAW CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_RAW CAP_NET_BIND_SERVICE
ExecStart=${AFT_PATH} daemon run --config /etc/aftertalk/daemon.json ${EXTRA_FLAGS}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5s

# Hardening. Shared folders stay writable wherever they are, home folders included.
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=/etc/aftertalk /var/lib/aftertalk /run/aftertalk

[Install]
WantedBy=multi-user.target
EOF

# Before the start: the first key turns on remote management, and a running daemon would not open its port for direct connections.
INVITE="$(runuser -u aftertalk -- "$AFT_PATH" daemon invite --config /etc/aftertalk/daemon.json \
  --role admin --label "Initial Admin")"

systemctl daemon-reload
systemctl enable aftertalk-daemon.service
# Not `enable --now`: that leaves a daemon from an earlier run going with its old options.
systemctl restart aftertalk-daemon.service

echo ""
echo "================================================================"
echo "AfterTalk headless daemon is running."
echo "================================================================"
if [[ -n "$NOT_APPLIED" ]]; then
  echo "Not applied: ${NOT_APPLIED}. The settings from the earlier installation were kept."
  echo "To change them, edit \"host_name\" and \"default_interface\" in /etc/aftertalk/daemon.json, then run:"
  echo "  sudo systemctl restart aftertalk-daemon"
  echo ""
fi
echo "$INVITE"
echo ""
echo "Paste the aftadmin1... key into the admin page at"
echo "https://codebutler.github.io/AfterTalk/admin/, or use it with 'aft daemon remote'."
echo ""
echo "To change settings here, run aft as the daemon's user, then reload:"
echo "  sudo -u aftertalk aft daemon config show"
echo "  sudo systemctl reload aftertalk-daemon"
