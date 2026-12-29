#!/usr/bin/env bash
# Launch Apple A/UX 3.1.1 in Snow inside a 100% headless Linux Docker container
# (Xvfb + Openbox + TAP bridge to AfterTalk's host l2_hub.py over UDP).
#
# All ROMs, disk images, and Snow binaries stay strictly external outside git
# (default: ~/AfterTalkTestVMs/aux311/).
#
# Required external files under AUX_DIR (default: ~/AfterTalkTestVMs/aux311):
#   - quadra800.rom          (1 MiB Macintosh Quadra 800 ROM)
#   - AUX_3_1_1GB.dsk        (golden A/UX 3.1 / 3.1.1 SCSI disk image; cloned CoW to aux311-work.dsk)
#   - snow-linux/snowemu     (Linux ARM64/x86_64 Snow binary with Quadra800 + TapBridge support)
#
# Example:
#   # 1. Start AfterTalk's host L2 UDP Ethernet hub
#   python3 scripts/vm-lab/l2_hub.py --host 0.0.0.0 --port 15339 --pcap /tmp/aux311.pcap &
#   # 2. Boot A/UX 3.1.1 headlessly in Docker
#   ./scripts/vm-lab/snow-docker/run-aux311.sh
#   # 3. Capture a headless screenshot at any time
#   docker exec aftertalk-snow-aux311 bash -c 'DISPLAY=:99 scrot -o /data/shots/screen.png'

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUX_DIR="${AUX_DIR:-${HOME}/AfterTalkTestVMs/aux311}"
SNOW_BIN_DIR="${SNOW_BIN_DIR:-${AUX_DIR}/snow-linux}"
IMAGE_TAG="${IMAGE_TAG:-aftertalk-snow-headless:latest}"
CONTAINER_NAME="${CONTAINER_NAME:-aftertalk-snow-aux311}"
HUB_PORT="${HUB_PORT:-15339}"
BRIDGE_CIDR="${BRIDGE_CIDR:-192.168.77.1/24}"
ROM_NAME="${ROM_NAME:-quadra800.rom}"
GOLDEN_DISK="${GOLDEN_DISK:-AUX_3_1_1GB.dsk}"
WORK_DISK="${WORK_DISK:-aux311-work.dsk}"
WORKSPACE_NAME="${WORKSPACE_NAME:-aux311-q800.snoww}"

for req in "${AUX_DIR}/${ROM_NAME}" "${SNOW_BIN_DIR}/snowemu"; do
    if [[ ! -f "${req}" ]]; then
        echo "Missing required external asset: ${req}" >&2
        exit 1
    fi
done

mkdir -p "${AUX_DIR}/shots"

if [[ ! -f "${AUX_DIR}/${WORK_DISK}" ]]; then
    if [[ ! -f "${AUX_DIR}/${GOLDEN_DISK}" ]]; then
        echo "Missing golden disk image: ${AUX_DIR}/${GOLDEN_DISK}" >&2
        exit 1
    fi
    echo "Creating throwaway working disk copy: ${AUX_DIR}/${WORK_DISK}"
    cp -c "${AUX_DIR}/${GOLDEN_DISK}" "${AUX_DIR}/${WORK_DISK}" 2>/dev/null \
        || cp "${AUX_DIR}/${GOLDEN_DISK}" "${AUX_DIR}/${WORK_DISK}"
fi

if [[ ! -f "${AUX_DIR}/${WORKSPACE_NAME}" ]]; then
    cat > "${AUX_DIR}/${WORKSPACE_NAME}" <<EOF
{
  "rom_path": "/data/${ROM_NAME}",
  "model": "Quadra800",
  "devices": [
    {
      "bus": "SCSI",
      "slot": "0",
      "model": "ScsiHardDisk",
      "function": {
        "HardDisk": {
          "media": "/data/${WORK_DISK}"
        }
      }
    },
    {
      "bus": "Built-in",
      "slot": "ethernet",
      "model": "BuiltInSonic",
      "function": {
        "Ethernet": {
          "mac": [8, 0, 7, 18, 52, 58],
          "link": { "TapBridge": "tap0" }
        }
      }
    },
    {
      "bus": "Built-in",
      "slot": "video",
      "model": "DjMemcVideo",
      "function": {
        "Display": {
          "monitor": "RGB16"
        }
      }
    }
  ]
}
EOF
fi

if ! docker image inspect "${IMAGE_TAG}" >/dev/null 2>&1; then
    echo "Building headless Snow Docker image (${IMAGE_TAG})..."
    docker build -t "${IMAGE_TAG}" "${SCRIPT_DIR}"
fi

docker rm -f "${CONTAINER_NAME}" >/dev/null 2>&1 || true

echo "Starting ${CONTAINER_NAME} (bridged to udp://host.docker.internal:${HUB_PORT})..."
exec docker run -d --name "${CONTAINER_NAME}" \
    --cap-add=NET_ADMIN \
    --device=/dev/net/tun \
    --add-host=host.docker.internal:host-gateway \
    -e "HUB_PORT=${HUB_PORT}" \
    -e "BRIDGE_CIDR=${BRIDGE_CIDR}" \
    -e "WORKSPACE=/data/${WORKSPACE_NAME}" \
    -v "${AUX_DIR}:/data" \
    -v "${SNOW_BIN_DIR}:/snow:ro" \
    -v "${SCRIPT_DIR}:/scripts:ro" \
    "${IMAGE_TAG}" \
    /scripts/entrypoint.sh "$@"
