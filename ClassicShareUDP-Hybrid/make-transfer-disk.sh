#!/bin/bash
# Create HFS disk image for transferring files to QEMU 68K Mac

DISK="transfer.dsk"
LABEL="Transfer"
SIZE_MB=10

set -e

echo "Creating ${SIZE_MB}MB HFS disk image..."
dd if=/dev/zero of="$DISK" bs=1m count=$SIZE_MB

echo "Formatting as HFS..."
hformat -l "$LABEL" "$DISK"

echo "Copying files..."
hmount "$DISK"

# Create directories
hmkdir :driver
hmkdir :driver:driver2.2
hmkdir :app

# Copy driver files
hcopy driver/adev.c :driver:
hcopy driver/atlk.c :driver:
hcopy driver/atlk.h :driver:
hcopy driver/vlog.h :driver:
hcopy driver/drvr.c :driver:
hcopy driver/driver2.2/driver.c :driver:driver2.2:
hcopy driver/driver2.2/driver.h :driver:driver2.2:
hcopy driver/driver2.2/drvrincludes.h :driver:driver2.2:
hcopy driver/driver2.2/THINKProc.c :driver:driver2.2:

# Copy app files
hcopy app/ClassicShareUDP.c :app:
hcopy app/SharedQueues.h :app:
hcopy driver/vlog.h :app:

# Set file types to TEXT/CWIE (CodeWarrior)
echo "Setting file types..."
hattrib -t TEXT -c CWIE :driver:adev.c
hattrib -t TEXT -c CWIE :driver:atlk.c
hattrib -t TEXT -c CWIE :driver:atlk.h
hattrib -t TEXT -c CWIE :driver:vlog.h
hattrib -t TEXT -c CWIE :driver:drvr.c
hattrib -t TEXT -c CWIE :driver:driver2.2:driver.c
hattrib -t TEXT -c CWIE :driver:driver2.2:driver.h
hattrib -t TEXT -c CWIE :driver:driver2.2:drvrincludes.h
hattrib -t TEXT -c CWIE :driver:driver2.2:THINKProc.c
hattrib -t TEXT -c CWIE :app:ClassicShareUDP.c
hattrib -t TEXT -c CWIE :app:SharedQueues.h
hattrib -t TEXT -c CWIE :app:vlog.h

humount

echo "Done! Attach $DISK to QEMU as a hard drive."
echo "Files will appear on a volume named '$LABEL'"

mv -v transfer.dsk  ~/macemu/shared/
