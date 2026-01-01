# Testing ClassicShare with Basilisk II

This guide explains how to set up a Classic Mac OS emulator for testing ClassicShare.

## Prerequisites

- A Macintosh ROM file (legally obtained)
- A Mac OS 8.1 or later install CD/image
- Basilisk II emulator

## Setting Up Basilisk II

### macOS Installation

```bash
brew install basilisk-ii
```

### Linux Installation

```bash
# Ubuntu/Debian
sudo apt install basilisk2

# Fedora
sudo dnf install BasiliskII
```

## Creating a Test Environment

### 1. Create a Disk Image

```bash
# Create a 500MB disk image
dd if=/dev/zero of=macos8.dsk bs=1M count=500
```

### 2. Configure Basilisk II

Create or edit `~/.basilisk_ii_prefs`:

```
rom /path/to/rom
disk macos8.dsk
ramsize 67108864
frameskip 0
modelid 14
cpu 4
fpu true
nocdrom false
ether slirp
udptunnel true
udpport 6066
```

### 3. Install Mac OS

1. Mount the Mac OS install CD
2. Boot Basilisk II
3. Initialize the hard disk with Drive Setup
4. Run the Mac OS installer

## Enabling File Sharing

### 1. Open the File Sharing Control Panel

- Apple Menu → Control Panels → File Sharing

### 2. Configure File Sharing

- Enter an owner name and password
- Enter a computer name
- Click "Start" to enable file sharing

### 3. Share a Folder

1. Select a folder in Finder
2. File → Sharing
3. Check "Share this item and its contents"
4. Set permissions as desired

## Configuring TCP/IP

### 1. Open TCP/IP Control Panel

- Apple Menu → Control Panels → TCP/IP

### 2. Configure Network

For SLiRP networking in Basilisk II:
- Connect via: Ethernet
- Configure: Manually or Using DHCP
- IP Address: (assigned by SLiRP, usually 10.0.2.x)

### 3. Note the IP Address

You'll need this to connect from ClassicShare.

## Testing the Connection

### 1. Start ClassicShare

Launch ClassicShare on your Mac.

### 2. Connect

- Click "Connect to Server"
- Enter the IP address from the emulator's TCP/IP control panel
- For SLiRP, use port forwarding if needed

### 3. Authenticate

- Use guest access or
- Enter the owner name and password from File Sharing

## Network Configuration for SLiRP

SLiRP creates a virtual network. To access the emulated Mac:

### Port Forwarding

Add to Basilisk II preferences:
```
redir tcp 10548:10.0.2.15:548
```

Then connect to `localhost:10548` in ClassicShare.

## EtherTalk (AppleTalk over Ethernet) Testing

ClassicShare's EtherTalk support uses raw Ethernet frames via a privileged XPC helper.
To test AppleTalk discovery and AFP over DDP:

1. Configure Basilisk II to use a bridged Ethernet interface (not SLiRP).
2. Enable AppleTalk in the Chooser on the emulated Mac.
3. Ensure the host Mac and emulator are on the same L2 segment.
4. Run the CLI on the host:

```bash
afp --list-servers --transport ethertalk
```

If servers do not appear, verify the host interface is the correct bridge and that
AppleTalk is enabled in the guest OS.

## Troubleshooting

### Can't See the Emulated Mac

1. Verify File Sharing is started
2. Check TCP/IP is configured
3. Try pinging from the emulated Mac to verify network

### Connection Refused

1. Ensure port 548 is not blocked
2. Check File Sharing is running
3. Verify the correct IP address

### Authentication Fails

1. Verify username matches Owner Name exactly
2. Password is case-sensitive
3. Try guest access first

## Alternative: SheepShaver

SheepShaver emulates PowerPC Macs and can run Mac OS 8.5-9.0.4:

```bash
brew install sheepshaver  # macOS
```

Configuration is similar to Basilisk II but supports later Mac OS versions with better AFP 2.2 support.

## Alternative: QEMU with Mac OS 9

QEMU can also emulate PowerPC Macs:

```bash
qemu-system-ppc -m 512 -boot d \
  -drive file=macos9.qcow2,format=qcow2 \
  -netdev user,id=net0,hostfwd=tcp::10548-:548 \
  -device sungem,netdev=net0
```

## Performance Tips

1. **Increase RAM** - 64MB or more helps performance
2. **Disable Extensions** - Boot with Shift key held to disable extensions
3. **Use Ethernet** - PPP/modem emulation is slower
4. **Fast Disk Access** - Use SSD for disk images
