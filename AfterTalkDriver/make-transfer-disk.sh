#!/bin/bash
# Create HFS disk image for transferring AfterTalkDriver sources to a Classic 68K Mac / QEMU VM.
# Usage: ./make-transfer-disk.sh [output-directory]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="${1:-$SCRIPT_DIR}"
DISK="$OUTPUT_DIR/transfer.dsk"
LABEL="Transfer"
SIZE_MB=10

for tool in hformat hmount hmkdir hcopy hattrib humount; do
    if ! command -v "$tool" >/dev/null 2>&1; then
        echo "Error: required hfsutils command '$tool' not found in PATH." >&2
        exit 1
    fi
done

mkdir -p "$OUTPUT_DIR"
rm -f "$DISK"

echo "Creating ${SIZE_MB}MB HFS disk image at $DISK..."
dd if=/dev/zero of="$DISK" bs=1048576 count="$SIZE_MB" status=none

echo "Formatting as HFS..."
hformat -l "$LABEL" "$DISK"

cleanup() {
    humount >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "Copying files..."
hmount "$DISK"

# Create directories
hmkdir :driver
hmkdir :driver:driver2.2
hmkdir :app

# Copy driver files (including unified SharedQueues.h)
hcopy "$SCRIPT_DIR/driver/adev.c" :driver:
hcopy "$SCRIPT_DIR/driver/atlk.c" :driver:
hcopy "$SCRIPT_DIR/driver/atlk.h" :driver:
hcopy "$SCRIPT_DIR/driver/vlog.h" :driver:
hcopy "$SCRIPT_DIR/driver/drvr.c" :driver:
hcopy "$SCRIPT_DIR/app/SharedQueues.h" :driver:
hcopy "$SCRIPT_DIR/driver/driver2.2/driver.c" :driver:driver2.2:
hcopy "$SCRIPT_DIR/driver/driver2.2/driver.h" :driver:driver2.2:
hcopy "$SCRIPT_DIR/driver/driver2.2/drvrincludes.h" :driver:driver2.2:
hcopy "$SCRIPT_DIR/driver/driver2.2/THINKProc.c" :driver:driver2.2:

# Copy app files
hcopy "$SCRIPT_DIR/app/AfterTalkUDP.c" :app:
hcopy "$SCRIPT_DIR/app/SharedQueues.h" :app:
hcopy "$SCRIPT_DIR/driver/vlog.h" :app:

# Set file types to TEXT/CWIE (CodeWarrior)
echo "Setting file types..."
for f in \
    :driver:adev.c \
    :driver:atlk.c \
    :driver:atlk.h \
    :driver:vlog.h \
    :driver:drvr.c \
    :driver:SharedQueues.h \
    :driver:driver2.2:driver.c \
    :driver:driver2.2:driver.h \
    :driver:driver2.2:drvrincludes.h \
    :driver:driver2.2:THINKProc.c \
    :app:AfterTalkUDP.c \
    :app:SharedQueues.h \
    :app:vlog.h; do
    hattrib -t TEXT -c CWIE "$f"
done

humount
trap - EXIT

echo "Done! Disk image created at: $DISK"
echo "Attach it to QEMU/BasiliskII/SheepShaver as a hard drive (volume '$LABEL')."
