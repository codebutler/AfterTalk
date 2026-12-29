#!/usr/bin/env bash
set -euo pipefail

# Bridge Snow's BuiltInSonic TAP interface (tap0) to tap_udp_bridge.py (tap1) via br0.
ip link add br0 type bridge stp_state 0
ip tuntap add dev tap0 mode tap
ip tuntap add dev tap1 mode tap
ip link set tap0 master br0
ip link set tap1 master br0
if [[ -n "${BRIDGE_CIDR:-}" ]]; then
    ip addr add "${BRIDGE_CIDR}" dev br0
fi
ip link set br0 up
ip link set tap0 up
ip link set tap1 up

python3 /scripts/tap_udp_bridge.py \
    --tap tap1 \
    --hub-host "${HUB_HOST:-host.docker.internal}" \
    --hub-port "${HUB_PORT:-15339}" > /tmp/bridge.log 2>&1 &

# Run Snow 100% headlessly inside Xvfb + Openbox with Mesa software GL.
Xvfb :99 -screen 0 1024x768x24 -ac +extension GLX +render -noreset > /tmp/xvfb.log 2>&1 &
export DISPLAY=:99
sleep 1
openbox > /tmp/openbox.log 2>&1 &
sleep 1

export LIBGL_ALWAYS_SOFTWARE=1
export MESA_GL_VERSION_OVERRIDE=3.3
export RUST_LOG="${RUST_LOG:-info,snow_core::net=debug,snow_core::mac::ethernet=debug}"

echo "Launching headless Snow workspace: ${WORKSPACE:-/data/aux311-q800.snoww}"
exec /snow/snowemu "${WORKSPACE:-/data/aux311-q800.snoww}" "$@"
