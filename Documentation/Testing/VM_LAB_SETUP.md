# AfterTalk Classic Mac QEMU VM Lab Setup Guide

This guide explains how to prepare immutable golden Classic Mac OS disk images locally under `$AFTERTALK_VM_DIR` (default `~/AfterTalkTestVMs/`, outside git) for use with `scripts/vm-lab/aft-vm-lab` and the Exhaustive Test Matrix (`docs/test-matrix/`).

> **Zero golden-image mutation:** `aft-vm-lab up` always creates throwaway copy-on-write (CoW) `qcow2` overlays (`qemu-img create -b ...`) and temporary copies of `pram.img` in `$AFTERTALK_VM_DIR/.runtime/`. Your golden base images are never written to during test runs.

---

## 1. Prerequisites

- **QEMU:** `brew install qemu` (provides `qemu-system-m68k`, `qemu-system-ppc`, `qemu-img`)
- **Python 3:** Built-in or Homebrew `python3` (zero third-party pip packages required)
- **Classic Mac Media & ROMs:** Local archival copies (e.g., `/Volumes/mediaz/Retro Mac/`) — **never commit ROMs or OS images to git**

Initialize the local VM directory and manifest:

```bash
./scripts/vm-lab/aft-vm-lab init
```

Expected directory layout:

```text
~/AfterTalkTestVMs/
├── manifest.json
├── sys761/                   # Phase 1 m68k (q800, MAC 52:54:00:af:07:61)
│   ├── disk.qcow2
│   ├── q800.rom
│   └── pram.img
├── macos81/                  # Phase 1 m68k (q800, MAC 52:54:00:af:08:10)
│   ├── disk.qcow2
│   ├── q800.rom
│   └── pram.img
├── macos86/                  # Phase 2 PPC (mac99, MAC 52:54:00:af:08:60)
│   └── disk.qcow2
├── macos922/                 # Phase 2 PPC (mac99, MAC 52:54:00:af:09:22)
│   └── disk.qcow2
└── netboot/                  # Optional MacOS9.nbi for NBT-* tests
```

---

## 2. Phase 1: Preparing `sys761` and `macos81` (`qemu-system-m68k -M q800`)

### 2.1 Copy Quadra 800 ROM & Create Golden `qcow2` Disks

From `/Volumes/mediaz/Retro Mac/macemu/`:

```bash
# Copy Quadra 800 ROM and baseline PRAM into both Phase 1 m68k profiles
cp "/Volumes/mediaz/Retro Mac/macemu/quadra.rom" ~/AfterTalkTestVMs/sys761/q800.rom
cp "/Volumes/mediaz/Retro Mac/macemu/quadra.rom" ~/AfterTalkTestVMs/macos81/q800.rom
cp "/Volumes/mediaz/Retro Mac/macemu/pram.img"   ~/AfterTalkTestVMs/sys761/pram.img
cp "/Volumes/mediaz/Retro Mac/macemu/pram.img"   ~/AfterTalkTestVMs/macos81/pram.img

# Option A: Convert an existing prepared raw disk image to qcow2 (required for savevm snapshots)
qemu-img convert -f raw -O qcow2 \
  "/Volumes/mediaz/Retro Mac/macemu/HD10_512_761.hda" \
  ~/AfterTalkTestVMs/sys761/disk.qcow2

# Option B: Create a fresh 2 GB qcow2 disk and install from ISO (e.g. macOS 7.6.1.iso or Mac OS 8.1 CD)
qemu-img create -f qcow2 ~/AfterTalkTestVMs/macos81/disk.qcow2 2G
```

To boot interactively once for OS installation or golden-image configuration (using a CD ISO if installing fresh):

```bash
qemu-system-m68k \
  -M q800 -m 128 \
  -bios ~/AfterTalkTestVMs/sys761/q800.rom \
  -g 800x600x8 \
  -drive file=~/AfterTalkTestVMs/sys761/pram.img,format=raw,if=mtd \
  -device scsi-hd,scsi-id=0,drive=hd0 \
  -drive file=~/AfterTalkTestVMs/sys761/disk.qcow2,media=disk,format=qcow2,if=none,id=hd0 \
  -device scsi-cd,scsi-id=3,drive=cd0 \
  -drive file="/Volumes/mediaz/Retro Mac/macemu/macOS 7.6.1.iso",media=cdrom,format=raw,readonly=on,if=none,id=cd0 \
  -netdev vmnet-shared,id=net0 \
  -device dp83932,netdev=net0,mac=52:54:00:af:07:61 \
  -qmp unix:/tmp/q800-prep.qmp,server=on,wait=off
```

*(For `macos81`, substitute `~/AfterTalkTestVMs/macos81/...` and MAC `52:54:00:af:08:10`.)*

### 2.2 Configure Guest Identity, Accounts, and Test Tools

Perform the following once inside each golden VM:

1. **Identity & AppleTalk:**
   - Open **Sharing Setup** (7.6.1) or **File Sharing** (8.1) and set Computer Name to:
     - `AfterTalk-761` (`sys761`)
     - `AfterTalk-81` (`macos81`)
   - Open **AppleTalk** Control Panel -> Connect via **Ethernet**.
   - Open **TCP/IP** Control Panel -> Connect via **Ethernet** (DHCP) for DSI/TCP tests (and keep a **MacIP** Location/Configuration saved for `MIP-*` tests).
2. **Standard Accounts & Services:**
   - Open **Users & Groups**: create user `testuser` with password `aftertalk`, allow user to connect to File Sharing and **Program Linking**, and enable **Guest** access.
   - Start **File Sharing** and share `Macintosh HD`.
   - Start **Program Linking**.
3. **Install `AfterTalkTestAgent`:**
   - Copy `scripts/vm-lab/AfterTalkTestAgent.applescript` into the VM (via AfterTalk AFP share or shared disk).
   - Open in **Script Editor** -> **Save As…** -> Format: **Application**, check **Stay Open** and **Never Show Startup Screen**.
   - Move `AfterTalkTestAgent` into `Macintosh HD:System Folder:Startup Items:`.
4. **Install Standard Classic Test Utilities** (from `/Volumes/mediaz/Retro Mac/`):
   - `SimpleText` (stock), `ResEdit`, `InterPoll_Admin.sit` (for `AT-005`), `timelord_1_6_tardis_1_4.sit_.hqx` (for `TIM-001`)
   - Printer drivers: `LaserWriter 8`, `ImageWriter`, `ImageWriter LQ`, `DeskWriter`, `Color_SW_2200.sit` / `Printer Share` (for `PRT-*`)
   - For `macos81`: `ARA_Client_Only_3.1.3.smi_.bin` (Remote Access over Modem port for `ARP-004`), `Desktop Printer Utility` (LPR `PRT-007`), and Netscape / IE (Retro Proxy `PRX-*`).

### 2.3 Seed Standard Test Fixtures (`Macintosh HD:AfterTalk Fixtures:`)

Create a folder `Macintosh HD:AfterTalk Fixtures:` containing:

- `Hello.txt` — plain ASCII text file
- `Café résumé.txt` and `™•£©.txt` — MacRoman accented/symbol filenames
- `1234567890123456789012345678901` — 31-byte maximum HFS filename
- `StyledSample` — SimpleText document with `'styl'` + embedded `'PICT'` resource fork
- `Beep.snd` — Classic `'snd '` resource file
- `4MB-Fixture.bin` — 4 MiB deterministic binary file (record host SHA-256)
- `Sample.bin` (MacBinary III), `Sample.hqx` (BinHex 4.0), `Sample.sit` (StuffIt Classic & 5)

### 2.4 Capture the Fast-Resume `ready` Snapshot

Once the VM boots cleanly to the Finder desktop with File Sharing, Program Linking, and `AfterTalkTestAgent` running idle:

```bash
# Save VMState snapshot named 'ready' via QMP while the golden VM is running
python3 -c '
import sys; sys.path.insert(0, "scripts/vm-lab")
from qmp import QMPClient
with QMPClient("/tmp/q800-prep.qmp") as c:
    print(c.human_monitor_command("savevm ready"))
    c.quit()
'
```

Verify readiness:

```bash
./scripts/vm-lab/aft-vm-lab init
./scripts/vm-lab/aft-vm-lab up --vms sys761,macos81 --dry-run
```

---

## 3. Phase 2: Preparing `macos86` and `macos922` (`qemu-system-ppc -M mac99`)

PowerPC guests use QEMU's built-in OpenBIOS (no external ROM or PRAM file required):

```bash
# Create golden qcow2 images
qemu-img create -f qcow2 ~/AfterTalkTestVMs/macos86/disk.qcow2  4G
qemu-img create -f qcow2 ~/AfterTalkTestVMs/macos922/disk.qcow2 4G

# Install Mac OS 9.2.2 from /Volumes/mediaz/Retro Mac/macos-922-uni.zip (extracted ISO)
qemu-system-ppc \
  -M mac99,via=pmu -m 512 -g 1024x768x32 \
  -boot d \
  -drive file=~/AfterTalkTestVMs/macos922/disk.qcow2,format=qcow2,media=disk \
  -drive file=/tmp/macos-922-uni.iso,format=raw,media=cdrom,readonly=on \
  -netdev vmnet-shared,id=net0 \
  -device sungem,netdev=net0,mac=52:54:00:af:09:22 \
  -qmp unix:/tmp/mac99-prep.qmp,server=on,wait=off
```

In addition to the Phase 1 checklist above:

- Set Computer Name to `AfterTalk-86` (`macos86`) or `AfterTalk-922` (`macos922`).
- Enable **File Sharing over TCP/IP** (and on 9.2.2 enable **Program Linking over TCP/IP** for `PPC-004`).
- Install `Remote Access` (`ARA_Client_Only_3.1.3` / stock 3.5/4.0), IE 5 / Classilla, Desktop Printer Utility, and (on `macos922`) Apple Network Assistant Client / ARD 1.0–1.2 for `ANA-*`.
- Optionally unpack `/Volumes/mediaz/Retro Mac/NetBoot9.dmg_.zip` into `~/AfterTalkTestVMs/netboot/` for `NBT-001..005`.
- Save the `ready` snapshot via QMP (`savevm ready`) just like Phase 1.

---

## 4. Daily Lab Workflow

```bash
# 1. Inspect QEMU commands without booting VMs
./scripts/vm-lab/aft-vm-lab up --vms sys761,macos81 --dry-run

# 2. Boot Phase 1 m68k VMs concurrently on shared L2 Ethernet (or --topology multi-zone)
./scripts/vm-lab/aft-vm-lab up --vms sys761,macos81

# 3. Check live status, VNC ports, and allocated ARAP serial PTYs
./scripts/vm-lab/aft-vm-lab status

# 4. Probe guest agent and capture lossless PNG screenshot via QMP
./scripts/vm-lab/aft-vm-lab exec sys761 ping
./scripts/vm-lab/aft-vm-lab screenshot sys761 /tmp/sys761.png

# 5. Import host `swift test` results & view the static Test Matrix dashboard
swift test > /tmp/swift-test.log 2>&1 || true
./scripts/vm-lab/aft-vm-lab import-swift-test /tmp/swift-test.log
python3 -m http.server -d docs/test-matrix 8080

# 6. Tear down VMs and delete throwaway CoW overlays
./scripts/vm-lab/aft-vm-lab down
```
