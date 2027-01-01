# AfterTalk Classic Mac QEMU VM Lab Setup Guide

This guide explains how `scripts/vm-lab/aft-vm-lab` works with local immutable Classic Mac OS disk images (auto-discovered from `~/macemu/` or stored under `$AFTERTALK_VM_DIR`, default `~/AfterTalkTestVMs/`, outside git) for the Exhaustive Test Matrix (`docs/test-matrix/`).

> **Zero golden-image mutation:** `aft-vm-lab up` always creates throwaway copy-on-write (CoW) `qcow2` overlays (`qemu-img create -f qcow2 -b <golden> -F <raw|qcow2> ...`) and temporary copies of PRAM images in `$AFTERTALK_VM_DIR/.runtime/`. Your golden images in `~/macemu/` or `~/AfterTalkTestVMs/` are never written to during test runs.

---

## 1. Prerequisites

- **QEMU:** `brew install qemu` (provides `qemu-system-m68k`, `qemu-system-ppc`, `qemu-img`, and `/opt/homebrew/share/qemu`)
- **Python 3:** Built-in or Homebrew `python3` (zero third-party pip packages required)
- **Classic Mac Media & ROMs:** Kept locally outside git (`~/macemu/` and/or `~/AfterTalkTestVMs/`) — **never commit ROMs or OS images to git**

Initialize the manifest (auto-discovers `~/macemu/macos755`, `~/macemu/macos761`, and `~/macemu/macos81` automatically):

```bash
./scripts/vm-lab/aft-vm-lab init
```

---

## 2. Phase 1 m68k Auto-Discovery (`~/macemu/` on `qemu-system-m68k -M q800`)

`aft-vm-lab` automatically discovers existing Quadra 800 VM bundles in `~/macemu/` (override with `$AFTERTALK_MACEMU_DIR` or `--macemu-dir`) and matches the exact `q800` configuration from `~/macemu/*/boot.sh`:

| VM ID | Aliases | Directory | Golden Disk (Raw, Read-Only Backing) | PRAM (Copied per Run) | Apple OUI MAC | VNC |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`sys755`** | `macos755`, `755` | `~/macemu/macos755/` | `MacOS7.5.5.img` | **`pram-32bit.img`** | `08:00:07:12:34:75` | `:10` (5910) |
| **`sys761`** | `macos761`, `761` | `~/macemu/macos761/` | `MacOS7.6.1.hda` | **`pram-24bit.img`** | `08:00:07:12:34:76` | `:11` (5911) |
| **`macos81`** | `81` | `~/macemu/macos81/` | `MacOS8.1.img` | **`pram-24bit.img`** | `08:00:07:12:34:81` | `:12` (5912) |

### Key `q800` Flags Used by `aft-vm-lab`

- **Machine & CPU:** `-M q800 -accel tcg,tb-size=256 -m 64 -g 800x600x24 -bios <quadra.rom>` (with `-L /opt/homebrew/share/qemu` on macOS)
- **Disk & PRAM safety:**
  - `qemu-img create -f qcow2 -b <golden-raw-disk> -F raw .runtime/<vm>/<vm>-overlay.qcow2` (zero conversion of raw base images required; `cache=writeback` on `scsi-hd`)
  - Copies `pram-32bit.img` (`sys755`) or `pram-24bit.img` (`sys761`, `macos81`) into `.runtime/<vm>/<vm>-pram.img`
- **ClassicVirtIO (`declrom`):** Automatically attached whenever `declrom` is present:
  - `-device nubus-virtio-mmio,romfile=<declrom>`
  - `-device virtio-tablet-device` (enables accurate QMP absolute mouse coordinates via `aft-vm-lab input --click x,y`)
  - `-device virtio-9p-device,fsdev=qemu-m68k-share,mount_tag=Shared` + `-fsdev local,id=qemu-m68k-share,security_model=none,path=<shared_dir>` (mounts host `shared/` folder directly in Classic Mac Finder for seeding fixtures or installing `AfterTalkTestAgent`)
- **Networking & `sudo` Handling:**
  - **Rootless `socket_vmnet` (`--socket-vmnet`, recommended on macOS):** Wraps QEMU with Homebrew's `socket_vmnet_client /opt/homebrew/var/run/socket_vmnet` (`-netdev socket,id=net0,fd=3` with `-net nic,model=dp83932,macaddr=...,netdev=net0` on `q800` or `-device sungem,netdev=net0,mac=...` on `mac99`). Requires **zero `sudo`** while providing real macOS `vmnet` L2 networking, built-in IPv4 DHCP (`192.168.105.0/24`), and native macOS BPF EtherTalk via the `socket_vmnet` bridge member interface (e.g. `aft talk discover --interface vmenet1` when your user is in the `access_bpf` group — note: pass the `vmenet*` member interface, not `bridge101`). Auto-detects `/opt/homebrew/opt/socket_vmnet/bin/socket_vmnet_client` and `/opt/homebrew/var/run/socket_vmnet`, overridable via `--socket-vmnet-path` / `AFTERTALK_SOCKET_VMNET_PATH` and `--socket-vmnet-client` / `AFTERTALK_SOCKET_VMNET_CLIENT`.
  - **Rootless L2 Hub (`--rootless-l2`):** Uses QEMU `-netdev dgram` + pure-Python `l2_hub.py` over localhost UDP (`aft --interface udp://127.0.0.1:<port>`), requiring zero `sudo`, zero `/dev/bpf`, and zero `vmnet` on both macOS and Linux (supports `--topology multi-zone` and `--pcap`).
  - Default (`--topology shared` on macOS): `-nic vmnet-shared,model=dp83932,mac=08:00:07:12:34:XX`. Because `vmnet-shared` requires root on macOS, `aft-vm-lab up` refreshes `sudo -v` once, launches QEMU under `sudo`, and adjusts QMP socket ownership (`chown`/`chmod 0660`) so subsequent non-root `status`, `screenshot`, `input`, and `down` commands communicate cleanly without `EACCES`.
  - Unprivileged user-mode (`--user-net`, optional repeatable `--guestfwd`): `-nic user,...` or `-netdev user,id=net0,guestfwd=...` — requires zero `sudo` (useful for quick boot/UI checks or forwarding privileged guest ports such as TCP `548` to unprivileged host ports).
  - Multi-zone router tests (`--topology multi-zone`): places Zone A (`sys755`, `sys761`) and Zone B (`macos81`, `macos922`) on isolated L2 multicast/tap segments so `aft router` can bridge them across separate zones.
- **Virtual Serial PTY (ARAP):** `-chardev pty,id=serial0 -serial chardev:serial0` allocates a host PTY (reported by `aft-vm-lab status` via QMP `query-chardev`) for `aft talk arap --serial <pty>`.
- **Display Mode:** Defaults to headless VNC (`-display none -vnc 127.0.0.1:<display>`); pass `--headed` on macOS for native `-display cocoa,swap-opt-cmd=on` + CoreAudio matching `boot.sh`.

---

## 3. Golden Guest Configuration Checklist (One-Time per VM)

Boot a golden image directly (e.g., via `~/macemu/macos81/boot.sh`) once to configure:

1. **Identity & Networking:**
   - Computer Name: `AfterTalk-755` (`sys755`), `AfterTalk-761` (`sys761`), `AfterTalk-81` (`macos81`), `AfterTalk-922` (`macos922`).
   - **AppleTalk** Control Panel -> Connect via **Ethernet**.
   - **TCP/IP** Control Panel -> Connect via **Ethernet** (DHCP) for DSI/TCP tests (plus a saved **MacIP** configuration for `MIP-*` tests).
2. **Accounts & Services:**
   - Create user `testuser` / password `afttest1` (8 characters max — Classic Mac OS Users & Groups / Sharing Setup truncates longer passwords) in **Users & Groups** with File Sharing & **Program Linking** enabled, plus **Guest** access enabled.
   - Share `Macintosh HD` and start **File Sharing** and **Program Linking**.
3. **Install `AfterTalkTestAgent` (via ClassicVirtIO `Shared` folder):**
   - Copy `scripts/vm-lab/AfterTalkTestAgent.applescript` into `~/macemu/macos*/shared/`.
   - Open it from the `Shared` volume in **Script Editor** -> **Save As…** -> Format: **Application**, check **Stay Open** and **Never Show Startup Screen**.
   - Move `AfterTalkTestAgent` into `Macintosh HD:System Folder:Startup Items:`.
4. **Install Standard Classic Test Utilities** (from `/Volumes/mediaz/Retro Mac/`):
   - `SimpleText`, `ResEdit`, `InterPoll_Admin.sit` (`AT-005`), `timelord_1_6_tardis_1_4.sit_.hqx` (`TIM-001`)
   - Printer drivers: `LaserWriter 8`, `ImageWriter`, `ImageWriter LQ`, `DeskWriter`, `Color_SW_2200.sit` / `Printer Share` (`PRT-*`)
   - On `macos81`+: `ARA_Client_Only_3.1.3.smi_.bin` (Remote Access over Modem port for `ARP-004`), `Desktop Printer Utility` (LPR `PRT-007`), and Netscape/IE (`PRX-*`).
5. **Seed Standard Test Fixtures (`Macintosh HD:AfterTalk Fixtures:`):**
   - `Hello.txt`, `Café résumé.txt`, `™•£©.txt`, `1234567890123456789012345678901` (31-byte max)
   - `StyledSample` (SimpleText with `'styl'` + `'PICT'`), `Beep.snd` (`'snd '`), `4MB-Fixture.bin`
   - `Sample.bin` (MacBinary III), `Sample.hqx` (BinHex 4.0), `Sample.sit` (StuffIt Classic & 5)

*(Optional fast-resume snapshots: raw `~/macemu` base images boot cold cleanly every time; if you convert a golden image to `qcow2` inside `~/AfterTalkTestVMs/<vm>/disk.qcow2` and run QMP `savevm ready`, `aft-vm-lab up` automatically passes `-loadvm ready` unless `--cold-boot` is given.)*

---

## 4. Phase 2: Preparing `macos922` (`qemu-system-ppc -M mac99`)

PowerPC guests use QEMU's built-in OpenBIOS (no external ROM or PRAM required). *(Note: Mac OS 8.0–8.6 is unsupported on upstream `qemu-system-ppc` OpenBIOS and is excluded from the lab.)*

```bash
qemu-img create -f qcow2 ~/AfterTalkTestVMs/macos922/disk.qcow2 4G

qemu-system-ppc \
  -M mac99,via=pmu -m 512 -g 1024x768x32 \
  -boot d \
  -drive file=~/AfterTalkTestVMs/macos922/disk.qcow2,format=qcow2,media=disk \
  -drive file=/tmp/macos-922-uni.iso,format=raw,media=cdrom,readonly=on \
  -nic vmnet-shared,model=sungem,mac=08:00:07:12:34:92 \
  -qmp unix:/tmp/mac99-prep.qmp,server=on,wait=off
```

- Enable **File Sharing over TCP/IP** (and **Program Linking over TCP/IP** on `macos922` for `PPC-004`).
- Install Remote Access, IE 5 / Classilla, Desktop Printer Utility, and ANA/ARD Client (`ANA-*`).
- Optionally unpack `/Volumes/mediaz/Retro Mac/NetBoot9.dmg_.zip` (or extract `MacOS92Default.nbi`) into `~/AfterTalkTestVMs/netboot/` for `NBT-001..005`.

### Diskless Classic Mac NetBoot 2.0 (`--netboot`)

`aft-vm-lab up --vms macos922 --netboot` boots a diskless `qemu-system-ppc -M mac99,via=pmu` guest (no local HD, no CoW overlay) for Classic Mac NetBoot 2.0 testing against `aft netboot serve`:

```bash
# Pure Open Firmware `boot enet:0` mode over socket_vmnet (requires firmware with `enet` support)
./scripts/vm-lab/aft-vm-lab up --vms macos922 --socket-vmnet --netboot

# Zero-sudo OpenBIOS CHRP NetBoot bootstrapper ISO mode (injects real BSDP SELECT ACK
# and boots TFTP-downloaded `Mac OS ROM`, forwarding .LANDisk TCP 548 -> aft netboot serve)
./scripts/vm-lab/aft-vm-lab up --vms macos922 --user-net \
  --guestfwd tcp:10.0.2.200:548-tcp:127.0.0.1:10548 \
  --netboot --netboot-iso /tmp/netboot-chrp.iso \
  --netboot-boot-cmd '" load cd:,\BOOT.FTH" eval'
```

*(Note: Upstream QEMU `openbios-ppc` does not ship an `enet` / `obp-tftp` driver for SunGEM. Executing Stage 1 BSDP `LIST`/`SELECT` and Stage 2 TFTP download of `Mac OS ROM` against `aft netboot serve`, then loading a tiny HFS+ISO CHRP bootstrapper that populates `/chosen/dhcp-response`, `/chosen/bsdp-response`, and `/chosen/bootpath = /pci@f2000000/ethernet@f:0` before booting the unmodified TFTP-downloaded `Mac OS ROM` exercises Apple's real `MacOS.elf` tag parser and `.LANDisk` AFP/COW shadow boot end-to-end with zero `sudo`.)*

---

## 5. Phase 3 Targets (`sys608`, `macosx104`, & Stretch `a2gs`)

Print copy-paste provisioning commands for any target directly from the harness:

```bash
./scripts/vm-lab/aft-vm-lab setup-guide --vms sys608,macosx104,a2gs
```

> **Zero golden-image mutation across all emulators:** `macosx104` uses throwaway QEMU `qcow2` CoW overlays (`-b`), while non-QEMU LocalTalk targets (`sys608`, `a2gs`) automatically clone your golden disk into `$AFTERTALK_VM_DIR/.runtime/<vm>/` (`cp -c` APFS CoW on macOS / `cp --reflink=auto` on Linux) and generate throwaway runtime configs before launching. Never commit copyrighted ROMs or OS media to git.

### 5.1 System 6.0.8 (`sys608` — Snow or Mini vMac over LocalTalk over UDP)

Targets **AFP 1.1 (`#200`)**, AppleShare 2.0, legacy `Desktop` file, AppleShare Workstation Boot, LocalTalk over UDP (`239.192.76.84:1954`), NBP, AEP, PAP, and TimeLord.

```bash
mkdir -p ~/AfterTalkTestVMs/sys608
# Install Snow Macintosh emulator (https://github.com/twvd/snow) or Mini vMac with LToUDP:
cargo install snowemu

# Place your user-supplied Mac SE/30 (or Mac Plus / SE) ROM & System 6.0.8 disk image:
#   ~/AfterTalkTestVMs/sys608/MacSE30.ROM      (or MacSE.ROM / MacPlus.ROM / vMac.ROM)
#   ~/AfterTalkTestVMs/sys608/System6.0.8.hda  (or System6.0.8.dsk with AppleShare 2.0)

./scripts/vm-lab/aft-vm-lab init
./scripts/vm-lab/aft-vm-lab up --vms sys608
aft afp serve --ltoudp --name "AfterTalk-608" --volume /tmp/share:Share
```

### 5.2 Mac OS X 10.4 Tiger PPC (`macosx104` — `qemu-system-ppc -M mac99,via=pmu`)

Targets **AFP 3.1/3.2 (`#201`)**, **DHX2**, UTF-8 long filenames, 64-bit `Ext` ops (`>2 GB`), Bonjour (`_afpovertcp._tcp`), ARD 1.x/2.x, Mac OS X `eppc://`, LPR printing, Retro Proxy, and MacIP/Router.

```bash
mkdir -p ~/AfterTalkTestVMs/macosx104
qemu-img create -f qcow2 ~/AfterTalkTestVMs/macosx104/disk.qcow2 8G

qemu-system-ppc \
  -L /opt/homebrew/share/qemu -M mac99,via=pmu -m 512 -g 1024x768x32 \
  -boot d \
  -drive file=~/AfterTalkTestVMs/macosx104/disk.qcow2,format=qcow2,media=disk,index=0 \
  -drive file=/path/to/MacOSX_10.4_Tiger_PPC.iso,format=raw,media=cdrom,readonly=on,index=2 \
  -netdev user,id=net0 -device sungem,netdev=net0,mac=08:00:07:12:34:a4

# Inside Tiger: create user `testuser` (`afttest1`), enable Personal File Sharing,
# Remote Apple Events (eppc://), and Apple Remote Desktop, then boot via:
./scripts/vm-lab/aft-vm-lab init
./scripts/vm-lab/aft-vm-lab up --vms macosx104 --socket-vmnet
```

### 5.3 Apple IIgs — GS/OS 6.0.1 (`a2gs` — Stretch Target via GSport / KEGS over LToUDP)

Targets **AFP 1.1 + 6-byte `ProDOS Info` (`$0F/$0200`, `#200`)**, AppleShare IIgs FST, LocalTalk over UDP (`239.192.76.84:1954`), NBP, PAP, and TimeLord.

```bash
mkdir -p ~/AfterTalkTestVMs/a2gs
# Install GSport (https://david-schmidt.github.io/gsport/) or KEGS with Slot 7 LToUDP bridging.
# Place your user-supplied ROM and GS/OS 6.0.1 disk image:
#   ~/AfterTalkTestVMs/a2gs/ROM3              (or ROM03 / ROM01)
#   ~/AfterTalkTestVMs/a2gs/GSOS6.0.1.2mg     (or .hdv / .po with AppleShare IIgs installed)

./scripts/vm-lab/aft-vm-lab init
./scripts/vm-lab/aft-vm-lab up --vms a2gs
aft afp serve --ltoudp --name "AfterTalk-IIgs" --volume /tmp/share:Share
```

---

## 6. Daily Lab Workflow

```bash
# 1. Inspect auto-discovered ~/macemu VMs and exact QEMU commands without booting
./scripts/vm-lab/aft-vm-lab init
./scripts/vm-lab/aft-vm-lab up --vms sys755,sys761,macos81 --dry-run

# 2. Boot VMs without sudo via Homebrew socket_vmnet (native vmnet L2 + BPF EtherTalk on vmenet1 + DHCP)
./scripts/vm-lab/aft-vm-lab up --vms macos81,macos922 --socket-vmnet
aft talk discover --interface vmenet1 --all

# Or boot Phase 1 m68k VMs via rootless L2 hub, vmnet-shared, or --user-net
./scripts/vm-lab/aft-vm-lab up --vms sys755,sys761,macos81 --rootless-l2
./scripts/vm-lab/aft-vm-lab up --vms sys755,sys761,macos81
./scripts/vm-lab/aft-vm-lab up --vms sys761,macos81 --user-net --headed

# 3. Check live status, VNC ports, ClassicVirtIO shared dirs, and ARAP serial PTYs
./scripts/vm-lab/aft-vm-lab status

# 4. Probe guest agent and capture lossless PNG screenshot via QMP
./scripts/vm-lab/aft-vm-lab exec sys761 ping
./scripts/vm-lab/aft-vm-lab screenshot sys761 /tmp/sys761.png

# 5. Import host `swift test` results & view the static Test Matrix dashboard
swift test > /tmp/swift-test.log 2>&1 || true
./scripts/vm-lab/aft-vm-lab import-swift-test /tmp/swift-test.log
python3 -m http.server -d docs/test-matrix 8080

# 6. Tear down VMs and delete throwaway CoW overlays & copied PRAM
./scripts/vm-lab/aft-vm-lab down
```

---

## 7. Automated Live Tests (Linux, No Local Media)

`scripts/vm-lab/live_tests.py` boots emulated Macs in Basilisk II and SheepShaver and works them through the Chooser and Finder against real `aft afp serve`, `aft print serve`, `aft p2p run`, `aft router start`, `aft macip start`, `aft talk dialin`, `aft ana` and `aft chat serve` processes. The [`Classic Mac tests`](../../.github/workflows/classic-mac.yml) workflow runs it on `main`, split over several machines, and on pull requests that change the tests or `classic/`. For any other branch, start it by hand with **Run workflow** on the Actions page, or with `gh api -X POST repos/codebutler/AfterTalk/actions/workflows/classic-mac.yml/dispatches -f ref=<branch>`.

| Test | What it proves | System 7.5.5 | Mac OS 8.1 |
| :--- | :--- | :--- | :--- |
| `copy` | Mount in the Chooser, copy both ways in the Finder; data and resource forks match byte for byte, and a folder link inside the share copies like a folder | `copy-7.5.5` | `copy-8.1` |
| `print` | Choose the printer, print a Stickies note with LaserWriter 8, and find its text on the page | `print-7.5.5` | `print-8.1` |
| `disconnect` | Pull the network cable mid-upload; the server drops the session, and the Mac remounts and uploads again | `disconnect-7.5.5` | `disconnect-8.1` |
| `friends` | Two P2P peers with the same network number connect at once; pick each one's zone in the Chooser and copy its files | `friends-7.5.5` | `friends-8.1` |
| `tunnel` | Two `aft router` processes joined by an AURP tunnel; pick the far zone in the Chooser and copy both ways | `tunnel-7.5.5` | `tunnel-8.1` |
| `networks` | One file server on two separate networks at once, without naming either; a guest on one and a user with a password on the other, both copy both ways | `networks-7.5.5` (with a Mac OS 8.1 Mac on the second network) | |
| `ltoudp` | `aft router` between the Mac's Ethernet and LocalTalk over UDP, with the file server on the LocalTalk side; copy both ways | `ltoudp-7.5.5` | |
| `tashtalk` | The same over two TashTalk adapters. `tashtalk_cable.py` runs the adapter's real firmware in two simulated microcontrollers on one LocalTalk line, at the speed of real LocalTalk; both are unplugged and plugged in again before the copy | | `tashtalk-8.1` |
| `killed` | Kill the server with `SIGKILL` and start it again; the file's Get Info comment and lock look the same | `killed-7.5.5` | `killed-8.1` |
| `macip` | Get an IP address from the MacIP gateway, connect to a TCP-only server on a nearly full disk by address and copy both ways | | `macip-8.1` |
| `macip-direct` | Get an address of a network from that network's own DHCP server, copy both ways with another computer there, and answer its ping | | `macip-direct-8.1` |
| `dial` | Dial `aft talk dialin` with Open Transport/PPP over a serial cable, connect by address and copy both ways | | `dial-8.1` |
| `assistant` | Manage a Mac that has Network Assistant client 3.6.1 (`assistant-8.1`) or 4.0.3 (`assistant4-8.1`) with `aft ana`: list, info, observe, message, lock, mouse and keyboard, open an app, copy a file, share a screen and shut down | | `assistant-8.1`, `assistant4-8.1` |
| `lobby` | Two linked computers, each with a network of its own; three Macs join the Lobby with GlobalTalk Chat and talk across the link | `lobby-7.5.5` (one Mac has 8.1) | |
| `arap` | Dial `aft talk dialin` with Apple Remote Access 3.1.3 (ARAP 2.0) over a serial cable, find a server behind it in the Chooser and copy both ways | | `arap-9.0.4` (Mac OS 9.0.4) |

To run it on Linux (x86_64, root needed for network interfaces):

```bash
sudo apt-get install -y basilisk2 hfsutils xvfb xdotool imagemagick ghostscript nodejs socat
sudo apt-get install -y gpsim-dev gputils g++ pkg-config libglib2.0-dev  # for the tashtalk test
swift build --product aft
sudo python3 scripts/vm-lab/live_tests.py --aft .build/debug/aft              # all tests but chat-7.5.5 and lobby-7.5.5, two per processor at a time
sudo python3 scripts/vm-lab/live_tests.py --aft .build/debug/aft copy-7.5.5   # one test
sudo python3 scripts/vm-lab/live_tests.py --aft .build/debug/aft --shard 1/2  # every other test, as each CI machine does
```

The ROM and disk images are the browser demo's, listed in `scripts/wasm/demo/machines.json`. They are downloaded to `/var/cache/aft-live/assets` and never committed. Network Assistant 4.0's client installer comes from the same place and is checked against its SHA-256. Every test gets its own bridge, servers and copy of the disk, so the tests cannot affect each other.

Screenshots of each step go to `/var/cache/aft-live/shots`, and the workflow uploads them as the `classic-mac-screenshots-*` artifacts, one per machine. `--print-screenshots` also writes them to the log as base64, for places that can read job logs but not artifacts.

`live_chat_probe.py` and `live_mcp_chat.py` test AfterTalk's own program for classic Macs (`classic/`), and need it built first:

- `live_chat_probe.py` starts it on System 6.0.8, 7.5.5, 8.1 and Mac OS 9.0.4 in one chat room. Every Mac must see every message once. `--minutes`, `--loss` (percentage of packets) and `--unplug` (seconds) make it harder.
- `live_mcp_chat.py` copies it to a Mac with `aft mcp`, opens it, looks at the screen, quits it and replaces it.

System 6 runs in [Snow](https://github.com/twvd/snow), which emulates a Macintosh SE/30 with a DaynaPORT Ethernet adapter. Release 1.6.0 needs a small fix before the Mac's driver accepts that adapter; `classic-mac.yml` has the steps.

`tashtalk_cable.py` also works on its own, for trying `aft` without an adapter:

```bash
sudo python3 scripts/vm-lab/tashtalk_cable.py /tmp/adapter-a /tmp/adapter-b   # wait for "ready"
.build/debug/aft afp serve --transport tashtalk --serial-device /tmp/adapter-a --volume ~/Share:Share
.build/debug/aft talk discover --transport tashtalk --serial-device /tmp/adapter-b
```

It simulates the chip with [gpsim](https://gpsim.sourceforge.net) and downloads the firmware, which is GPL-3.0, instead of keeping a copy here. It does not model the line's electrical side (noise, termination, clocks that drift apart), so it does not replace a test with a real adapter and a real Mac.

Three more scripts test what these emulators cannot:

- `live_fuse_test.py` mounts a server on Linux with `aft afp mount`, checks reading, writing, names and Mac attributes, kills the server at awkward moments, and unmounts from outside. It needs `fuse3`.
- `live_netboot_test.py` starts a diskless Power Mac in QEMU from `aft netboot serve`. The script asks for the server over BOOTP and downloads `Mac OS ROM` over TFTP in place of Open Firmware, because QEMU's firmware has no network driver. Then Apple's own network disk driver logs in to the server and starts Mac OS 9. It needs `qemu-system-ppc openbios-ppc seabios genisoimage nftables ethtool`.
- `live_apple2_test.py` starts a diskless Apple IIgs (ROM 03) in [GSport](https://sourceforge.net/projects/gsport/) from `aft netboot serve --apple2`, once as a guest and once with a password. Apple's own code downloads the boot files, logs in and starts ProDOS 8, and the test then saves, loads and saves a BASIC program on the server. As a guest, saving must fail. The script compiles GSport, which needs `g++ make libpcap-dev libxext-dev libx11-dev xfonts-base`, and sets the IIgs's battery RAM as its Control Panel would. GSport's network bridge needs an AppleTalk router, so `aft router start` runs too.

Not covered: starting GS/OS from the network, because the boot files on the asset host only have ProDOS 8, and the Apple IIe Workstation Card.

`arap-9.0.4` also needs [SheepShaver](https://github.com/kanjitalk755/macemu), which Ubuntu does not package. `classic-mac.yml` shows how to build it. Apple's installer for the client accepts Mac OS 8.1, where the client then cannot start because it needs a PowerPC, and refuses Mac OS 9. So the test installs it on an emulated Mac OS 8.1 and copies the files to the Mac OS 9.0.4 disk.

To add a Mac that Basilisk II or SheepShaver can run, add it to `machines.json`, describe where things are on its screen in a `Desktop` in `live_tests.py`, and list its tests in `TESTS`.
