# Documentation Index for ClassicShare

## Critical Workflow Rules

### Log File Analysis - ALWAYS Use Subagent
**IMPORTANT**: When analyzing log files (*.log, debug output, packet captures, etc.):
1. **NEVER** read large log files directly into the primary context
2. **ALWAYS** spawn a Task agent (subagent_type: "general-purpose") to analyze log files
3. The subagent should extract only the relevant findings (errors, patterns, specific lines)
4. Return a concise summary to the primary context

Example prompt for the subagent:
```
Analyze the log file at /path/to/file.log. Look for:
- Errors or failures
- [specific pattern you're investigating]
Return only the relevant lines and a brief summary of findings.
```

This preserves the primary context window for actual development work.

### Protocol Implementation - ALWAYS Consult Documentation First
**IMPORTANT**: When implementing or debugging protocol features (AFP, ASP, ATP, SMB, NTLM, etc.):
1. **NEVER** guess how a protocol works based on general knowledge
2. **ALWAYS** read the relevant spec in `Documentation/` before writing code
3. These protocols have subtle, non-obvious requirements that will cause bugs if guessed
4. **ALWAYS** spawn a Task agent (subagent_type: "general-purpose") to research documentation
   - The spec files are large and will bloat the primary context
   - Have the subagent find and summarize the relevant sections
   - Return only the specific details needed for implementation

Quick reference for which spec to consult:
- **AFP commands/responses**: `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter13_AppleTalk_Filing_Protocol.txt` or `AppleTalk_Filing_Protocol_Version_2.1.txt`
- **ASP session/write flow**: `Inside_AppleTalk_..._Chapter11_AppleTalk_Session_Protocol.txt`
- **ATP transactions**: `Inside_AppleTalk_..._Chapter09_AppleTalk_Transaction_Protocol.txt`
- **SMB2/3 messages**: `Documentation/[MS-SMB2]-250728.txt`
- **NTLM auth**: `Documentation/[MS-NLMP].txt`
- **DCE/RPC**: `Documentation/[MS-RPCE].txt`

Example prompt for documentation research:
```
Read Documentation/[MS-SMB2]-250728.txt and find the specification for FSCTL_PIPE_TRANSACT.
Return: the FSCTL code value, input/output buffer formats, and any error conditions.
```

### Verify Your Work - ALWAYS Test After Changes
**IMPORTANT**: After implementing or fixing protocol code, ALWAYS verify it works:
1. **Build first**: `swift build` - fix any compilation errors
2. **Run the appropriate test command** from the "Testing with csafp" section below
3. **Redirect output to a file** and check exit status (see testing section for patterns)
4. **Use a subagent to analyze test output** if debugging is needed

Don't assume code works just because it compiles. These protocols have complex interactions that only manifest at runtime. Common verification commands:

```bash
# Build
swift build

# Quick EtherTalk connection test
.build/debug/csafp afp connect --transport ethertalk --host 65280.226.251 \
  --user Eric --pass password --command "ls" \
  > /tmp/test.log 2>&1 && echo "SUCCESS" || echo "FAILED"

# Check for errors in output
grep -i "error\|fail\|timeout" /tmp/test.log
```

If tests fail, use a subagent to analyze the log file rather than reading it directly.

---

## Build Requirements

- **Swift 6.2+** required (uses `swift-binary-parsing` which requires Swift 6.2)
- **macOS**: Native build with Xcode 16+ or Swift 6.2 toolchain
- **Linux**: Swift 6.2+ (Ubuntu 22.04 or later)
  - EtherTalk requires root privileges for raw packet access (AF_PACKET sockets)

### Installing Swift on Linux

Swift is **not available via apt**. Download directly from swift.org:

```bash
# Download Swift (Ubuntu 24.04 x86_64 example)
cd /tmp
curl -LO https://download.swift.org/swift-6.2.3-release/ubuntu2404/swift-6.2.3-RELEASE/swift-6.2.3-RELEASE-ubuntu24.04.tar.gz

# Extract
tar xzf swift-6.2.3-RELEASE-ubuntu24.04.tar.gz

# Add to PATH (for current session)
export PATH=/tmp/swift-6.2.3-RELEASE-ubuntu24.04/usr/bin:"$PATH"

# Verify
swift --version
```

**For other platforms**, find the correct URL at:
- Ubuntu 24.04: https://www.swift.org/install/linux/ubuntu/24_04/
- Ubuntu 22.04: https://www.swift.org/install/linux/ubuntu/22_04/

### Building the Project

```bash
swift build          # Debug build
swift build -c release  # Release build
swift test           # Run tests
```

The binary will be at `.build/debug/csafp` (or `.build/release/csafp`).

---

This repository includes extracted AppleTalk/AFP references for use by agents and tools.
AppleTalk/AFP PDFs and TXT conversions live under `Documentation/AppleTalk/`.
Inside Macintosh PDFs and TXT conversions live under `Documentation/Inside Macintosh/`.

## Text Sources (Preferred)
- `Documentation/AppleTalk/AFP.txt`
- `Documentation/AppleTalk/ASP.txt`
- `Documentation/AppleTalk/ATP.txt`
- `Documentation/AppleTalk/NBP.txt`
- `Documentation/AppleTalk/Introduction_to_AppleTalk.txt`
- `Documentation/AppleTalk/DDP.txt`
- `Documentation/AppleTalk/ZIP.txt`
- `Documentation/AppleTalk/Preface.txt`
- `Documentation/AppleTalk/IEEE_802_2_1998.txt`
- `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990.txt`
- `Documentation/AppleTalk/AppleTalk_Filing_Protocol_Version_2.1.txt`
 
## Inside Macintosh (TXT)
- `Documentation/Inside Macintosh/NetworkingOT/NetworkingOpenTransport.txt`
- `Documentation/Inside Macintosh/Devices/Device_Manager.txt`
- `Documentation/Inside Macintosh/Devices/Slot_Manager.txt`
- `Documentation/Inside Macintosh/Memory/Intro_to_Mem_Mgmt.txt`
- `Documentation/Inside Macintosh/Memory/Memory_Manager.txt`
- `Documentation/Inside Macintosh/Processes/Process_Manager.txt`
- `Documentation/Inside Macintosh/Processes/Segment_Manager.txt`
- `Documentation/Inside Macintosh/Operating_System_Utilities/Gestalt_Manager.txt`
- `Documentation/Inside Macintosh/Networking/LAP_Manager.txt`
- `Documentation/Inside Macintosh/Networking/Multinode_Architecture.txt`
- `Documentation/Inside Macintosh/MacintoshToolboxEssentials.txt`
 
PDFs exist alongside these TXT files in `Documentation/AppleTalk/` but are omitted here to keep the index concise.

## Inside AppleTalk: Chapter Extracts (TXT)
These are extracted from `Inside_AppleTalk_Second_Edition_1990.txt` for easier ingestion.
- Chapter 01 LocalTalk Link Access Protocol: `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter01_LocalTalk_Link_Access_Protocol.txt`
- Chapter 02 AppleTalk Address Resolution Protocol (AARP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter02_AppleTalk_Address_Resolution_Protocol.txt`
- Chapter 03 EtherTalk and TokenTalk Link Access Protocols: `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter03_EtherTalk_and_TokenTalk_Link_Access_Protocols.txt`
- Chapter 04 Datagram Delivery Protocol (DDP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter04_Datagram_Delivery_Protocol.txt`
- Chapter 05 Routing Table Maintenance Protocol (RTMP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter05_Routing_Table_Maintenance_Protocol.txt`
- Chapter 06 AppleTalk Echo Protocol (AEP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter06_AppleTalk_Echo_Protocol.txt`
- Chapter 07 Name Binding Protocol (NBP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter07_Name_Binding_Protocol.txt`
- Chapter 08 Zone Information Protocol (ZIP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter08_Zone_Information_Protocol.txt`
- Chapter 09 AppleTalk Transaction Protocol (ATP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter09_AppleTalk_Transaction_Protocol.txt`
- Chapter 10 AppleTalk Data Stream Protocol (ADSP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter10_AppleTalk_Data_Stream_Protocol.txt`
- Chapter 11 AppleTalk Session Protocol (ASP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter11_AppleTalk_Session_Protocol.txt`
- Chapter 12 Printer Access Protocol (PAP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter12_Printer_Access_Protocol.txt`
- Chapter 13 AppleTalk Filing Protocol (AFP): `Documentation/AppleTalk/Inside_AppleTalk_Second_Edition_1990_Chapter13_AppleTalk_Filing_Protocol.txt`

## What to Read for AFP Work
- Protocol overview and terminology: `Documentation/AppleTalk/Introduction_to_AppleTalk.txt`
- AFP basics (Apple guide excerpt): `Documentation/AppleTalk/AFP.txt`
- ASP client-side details: `Documentation/AppleTalk/ASP.txt`
- ATP transaction layer: `Documentation/AppleTalk/ATP.txt`
- NBP name lookup: `Documentation/AppleTalk/NBP.txt`
- Full specs and call details: Inside AppleTalk chapter extracts listed above
- AFP 2.1 extensions (AppleShare 3.0 DK): `Documentation/AppleTalk/AppleTalk_Filing_Protocol_Version_2.1.txt`

## What to Read for AppleTalk ADEV/Driver Work
- Device driver lifecycle and resources: `Documentation/Inside Macintosh/Devices/Device_Manager.txt`
- AppleTalk connection files (`'adev'`) and LAP Manager behavior: `Documentation/Inside Macintosh/Networking/LAP_Manager.txt`
- Multinode behavior and receive routines: `Documentation/Inside Macintosh/Networking/Multinode_Architecture.txt`
- Protocol stack overview and terminology: `Documentation/AppleTalk/Introduction_to_AppleTalk.txt`
- Open Transport networking APIs (UDP/TCP, endpoint setup): `Documentation/Inside Macintosh/NetworkingOT/NetworkingOpenTransport.txt`
- Memory allocation and zones: `Documentation/Inside Macintosh/Memory/Intro_to_Mem_Mgmt.txt`
- Memory Manager API details: `Documentation/Inside Macintosh/Memory/Memory_Manager.txt`
- Background processing and task scheduling: `Documentation/Inside Macintosh/Processes/Process_Manager.txt`
- Segment loading/unloading: `Documentation/Inside Macintosh/Processes/Segment_Manager.txt`
- Slot Manager (NuBus, drivers): `Documentation/Inside Macintosh/Devices/Slot_Manager.txt`
- Gestalt system feature queries: `Documentation/Inside Macintosh/Operating_System_Utilities/Gestalt_Manager.txt`
- Toolbox essentials and system services overview: `Documentation/Inside Macintosh/MacintoshToolboxEssentials.txt`

## Notes and Cross-References
- `Documentation/Inside Macintosh/Networking/LAP_Manager.txt` references AARP, RTMP, Multinode Architecture, and IEEE 802.2; see Inside AppleTalk for those chapters.
- `Documentation/AppleTalk/DDP.txt` references NBP and AEP; see Inside AppleTalk for full protocol specs.
- `Documentation/AppleTalk/ZIP.txt` references ATP and Inside AppleTalk for the full ZIP spec.
- `Documentation/AppleTalk/Preface.txt` points to ADSP, Device Manager, Multinode Architecture, and Ethernet/Token Ring/FDDI chapters.
- `Documentation/AppleTalk/AppleTalk_Filing_Protocol_Version_2.1.txt` is from the AppleShare 3.0 Developer's Kit.
- `Documentation/Inside Macintosh/Devices/Device_Manager.txt` references many Inside Macintosh chapters (Resource Manager, Queue Utilities, Slot Manager, Start Manager, Finder Interface, etc.).
- `Documentation/Inside Macintosh/Networking/Multinode_Architecture.txt` references DDP, NBP, AEP, LAP Manager, and Inside AppleTalk for detailed specs.
- `Documentation/AppleTalk/IEEE_802_2_1998.txt` is the IEEE LLC (802.2) standard.
- The Apple guide chapters (AFP/ASP/ATP/NBP/LAP/DDP/ZIP) are workstation-side APIs; Inside AppleTalk has detailed protocol specs.

---

## Microsoft Protocol Documentation (SMB/RPC)

The SMB server implementation uses Microsoft's Open Specifications for protocol details.

### SMB Protocol Specs
- `Documentation/[MS-SMB2]-250728.txt` - **SMB2/SMB3 Protocol** - Core SMB2/3 protocol specification including:
  - Message formats (NEGOTIATE, SESSION_SETUP, TREE_CONNECT, CREATE, READ, WRITE, IOCTL, etc.)
  - FSCTL codes for named pipes (FSCTL_PIPE_TRANSACT = 0x0011C017)
  - Authentication flow with NTLMSSP
  - Named pipe operations for RPC transport

### Authentication Specs
- `Documentation/[MS-NLMP].txt` - **NT LAN Manager (NTLM) Authentication Protocol** - NTLMSSP authentication including:
  - NEGOTIATE_MESSAGE, CHALLENGE_MESSAGE, AUTHENTICATE_MESSAGE structures
  - NTLMv1/NTLMv2 response calculation
  - Session key derivation
  - The Version field (8 bytes) required when NTLMSSP_NEGOTIATE_VERSION flag is set

- `Documentation/[MS-SPNG].txt` - **SPNEGO Protocol Extensions** - GSS-API wrapper for authentication tokens:
  - NegTokenInit and NegTokenResp structures
  - When to use raw NTLMSSP vs SPNEGO-wrapped (match what client sends)

### RPC Protocol Specs
- `Documentation/[MS-RPCE].txt` - **Remote Procedure Call Protocol Extensions** - DCE/RPC over named pipes:
  - PDU types: bind (0x0B), bind_ack (0x0C), request (0x00), response (0x02)
  - PDU header format (rpc_vers, rpc_vers_minor, PTYPE, pfc_flags, packed_drep, frag_length, auth_length, call_id)
  - Presentation context negotiation
  - NDR (Network Data Representation) encoding

- `Documentation/[MS-SRVS].txt` - **Server Service Remote Protocol** - Share enumeration RPC interface:
  - Interface UUID: `4b324fc8-1670-01d3-1278-5a47bf6ee188`
  - NetrShareEnum (Opnum 15) - Enumerate shares on a server
  - SHARE_INFO_1 structure (shi1_netname, shi1_type, shi1_remark)
  - SHARE_ENUM_STRUCT and related container types

### What to Read for SMB Server Work
- SMB2 protocol basics and message formats: `[MS-SMB2]-250728.txt` sections 2.2.x
- IOCTL handling for named pipes: `[MS-SMB2]-250728.txt` section 3.3.5.15
- NTLMSSP authentication flow: `[MS-NLMP].txt` section 3.1.5
- NTLMSSP message structures: `[MS-NLMP].txt` section 2.2
- DCE/RPC bind/request flow: `[MS-RPCE].txt` (references [C706] for PDU formats)
- Share enumeration RPC: `[MS-SRVS].txt` section 3.1.4.8 (NetrShareEnum)

### Key Implementation Notes

#### SMB1 to SMB2 Negotiation
macOS Finder sends SMB1 negotiate first (protocol ID 0x424D53FF = "\xFF SMB"). The server must detect this and respond with SMB2 negotiate to upgrade the connection.

#### NTLMSSP Authentication Flow
1. Client sends NTLMSSP_NEGOTIATE (type 1) in SESSION_SETUP
2. Server responds with NTLMSSP_CHALLENGE (type 2) + STATUS_MORE_PROCESSING_REQUIRED
3. Client sends NTLMSSP_AUTH (type 3) in second SESSION_SETUP
4. Server validates and returns STATUS_SUCCESS

**Critical**: The CHALLENGE_MESSAGE must include the 8-byte Version field when NTLMSSP_NEGOTIATE_VERSION flag is set, otherwise the response will be rejected.

#### Named Pipe RPC (srvsvc)
Finder enumerates shares via DCE/RPC over the `srvsvc` named pipe on IPC$:
1. TREE_CONNECT to `\\server\IPC$`
2. CREATE `srvsvc` pipe
3. IOCTL with FSCTL_PIPE_TRANSACT containing DCE/RPC bind request
4. Server responds with bind_ack
5. IOCTL with FSCTL_PIPE_TRANSACT containing NetrShareEnum request (opnum 15)
6. Server responds with share list in NDR format

---

## Building ADEV/ATLK Resources with Retro68

This section documents hard-won knowledge about building AppleTalk network extensions (ADEV/ATLK resources) using the Retro68 GCC cross-compiler.

### Overview

An AppleTalk alternate network implementation consists of two resources:
- **ADEV** (`'adev'`): Appears in the Network control panel, handles user selection
- **ATLK** (`'atlk'`): Contains the actual LAP (Link Access Protocol) implementation

Both are loaded as flat binary code resources into the system heap. They must be **position-independent** since they're loaded at arbitrary addresses.

### Reference Implementation

AVPN 0.4.9.1 (`avpn0.4.9.1/sources/`) provides a working reference:
- `adev.c` - ADEV resource implementation
- `atlk.c` - ATLK resource with inline assembly
- `drvr.c` - MacTCP UDP usage patterns

### Current Driver Implementation (ClassicShareUDP-Hybrid)

The active ClassicShare UDP driver uses a **hybrid architecture** with two components:

**CFM Application** (`ClassicShareUDP-Hybrid/app/`):
- `ClassicShareUDP.c` - Main CFM app using Open Transport for UDP
- Handles actual UDP send/receive via OT APIs
- Polls `SharedQueues` via Gestalt `'CSUP'` for communication with driver
- Built with CodeWarrior as 68K application

**ATLK/DRVR Driver** (`ClassicShareUDP-Hybrid/driver/`):
- `atlk.c` - ATLK resource, handles LAP Manager callbacks and packet dispatch
- `drvr.c` - RAM driver (DRVR resource), polls SharedQueues and dispatches to ATLK
- `adev.c` - ADEV resource for Network control panel
- `atlk.h` - Shared definitions including `SharedQueues` structure
- `vlog.h` - Header-only logging library (MMIO writes to QEMU virtio console, interrupt-safe)
- Built with CodeWarrior on Classic Mac (see `BUILD.md`)

**SharedQueues Mechanism**:
- Driver allocates `SharedQueues` structure and registers via Gestalt `'CSUP'`
- CFM app finds queues via Gestalt lookup
- `outQueue[]`: Driver → App (packets to send via UDP)
- `inQueue[]`: App → Driver (received UDP packets)
- App calls `kCSUDPKick` control code to notify driver of incoming packets
- Driver uses deferred tasks (`DTInstall`) to dispatch packets at task time

**Key Technical Notes**:
- Real AppleTalk drivers call socket listeners from **interrupt context**
- Our driver simulates this using deferred tasks via `ScheduleDrain()`
- The `accRun` timer callback runs at interrupt time (cannot call DTInstall safely)
- Packet dispatch happens via `LRdDispatch` in ATLK code

**Build Process** (on Classic Mac):
1. Copy source files to Classic Mac (use `make-transfer-disk.sh`)
2. Open CodeWarrior projects: `ATLK.µ`, `DRVR.µ`, `App.µ`
3. Build each project (Cmd+M)
4. Combine resources using ResEdit or build script
5. Install extension and restart

#### Transferring Source Files to Classic Mac

Use the `make-transfer-disk.sh` script to create an HFS disk image with source files:

```bash
cd ClassicShareUDP-Hybrid
./make-transfer-disk.sh
```

**Prerequisites** (macOS):
- `hfsutils` package: `brew install hfsutils`

**What it does**:
1. Creates a 10MB HFS disk image (`transfer.dsk`)
2. Copies driver source files (`driver/*.c`, `driver/*.h`)
3. Copies app source files (`app/*.c`, `app/*.h`)
4. Sets file types to `TEXT/CWIE` (CodeWarrior recognizes these)
5. Moves the disk to `~/macemu/shared/`

**Using with QEMU**:
- Attach `transfer.dsk` as an additional hard drive in QEMU
- The volume appears as "Transfer" on the Classic Mac desktop
- Copy files from Transfer to your CodeWarrior project folder

**Manual file transfer alternative**:
If hfsutils isn't available, use a shared folder or network transfer to copy files.


### Build Structure (3-Step Process)

The build produces a single file containing both resources:

```
Step 1: Compile ADEV
  classicshare_udp_adev_entry.s  -->  ClassicShareUDP_ADEV.flt (flat binary)

Step 2: Compile ATLK
  classicshare_udp_atlk_combined.c  -->  ClassicShareUDP_ATLK.flt (flat binary)

Step 3: Embed as Resources (via Rez)
  ClassicShareUDP_ADEV.flt  -->  'adev' resource ID 172
  ClassicShareUDP_ATLK.flt  -->  'atlk' resource ID 172
  + icons, strings, etc.

  Output: ClassicShareUDP.bin (MacBinary) / ClassicShareUDP.dsk (disk image)
          File type: 'adev', Creator: 'RCB2'
```

Key points:
- ADEV and ATLK must have **matching resource IDs** (both 172)
- The final file type must be `'adev'`
- The file goes in the Extensions folder (or System Folder on older Mac OS)
- Restart required after installation

### Resource File Structure (classicshare_udp.r)

```c
// Define code resource types
type 'adev' { RETRO68_CODE_TYPE };
type 'atlk' { RETRO68_CODE_TYPE };

// Embed the flat binaries as resources (IDs must match!)
resource 'adev' (172, "adev", purgeable, locked) {
    dontBreakAtEntry, $$read(ADEV_FLT)
};
resource 'atlk' (172, "atlk", locked, sysHeap) {
    dontBreakAtEntry, $$read(ATLK_FLT)
};

// Required supporting resources
resource 'STR ' (-4032, "ADEV Name") { "ClassicShare UDP" };
// Plus icons at -4032: ICN#, icl4, icl8, ics#, ics4, ics8
```

### Testing

#### Basic ADEV Testing (Retro68 build)
1. Build with `make` in `ClassicShareUDP/build-m68k/`
2. Copy `ClassicShareUDP.dsk` to emulator or real Mac
3. Install the ADEV in Extensions folder
4. Restart and check Network control panel
5. If it appears without crashing, the basic structure is correct
6. Select it and verify no Address Error occurs

#### AFP Protocol Testing (ClassicShareUDP-Hybrid)

**Prerequisites**:
- Classic Mac running with ClassicShare UDP driver installed
- CFM app (`ClassicShareUDP`) running on the Classic Mac
- Personal File Sharing enabled on the Classic Mac
- macOS host with test script

**Test Script**:
```bash
# Run AFP test against Classic Mac
./test-csafp.sh --debug --transport udp --host <net>.<node>.<socket> --user <username> --pass <password>

# Example:
./test-csafp.sh --debug --transport udp --host 0.226.251 --user Eric --pass password
```

**Address Format**: AppleTalk address is `net.node.socket`:
- `net`: Network number (0 for non-extended networks)
- `node`: Node number of the Classic Mac (e.g., 226)
- `socket`: Socket number (251 = SLS for GetStatus, session socket for commands)

**Log Files** (created in `./logs/`):
- `csafp_YYYYMMDD_HHMMSS.log` - Client-side AFP protocol log
- `vlog_YYYYMMDD_HHMMSS.log` - Driver-side log from Classic Mac (via VLog)

**What to Look For in vlog**:

Success indicators:
- `ATLK RX: len=X lap=1 ...` - Packet received
- `ATLK: >>LRdDispatch sock=X` - Dispatching to socket listener
- `ATLK: <<LRdDispatch sock=X result=0` - Dispatch succeeded (0 = no error)
- `ATLK TX: node=X dst=Y src=Z type=3 atp=0x80 TResp` - Response sent (TResp = ATP response)

Error indicators:
- `result=FFXX` - Dispatch failed (negative error code)
- No `ATLK TX:` after `ATLK RX:` with `ASP=Command` - AFP not responding
- `queues=NULL` or garbage pointer values - Memory corruption
- Crash/freeze after VBL logging - Interrupt context issue

**Test Sequence** (what should happen):
1. GetStatus (ASP func 3) → Server info returned
2. OpenSession (ASP func 4) → Session ID assigned
3. FPLogin (ASP func 2, AFP cmd 0x12) → Authentication response
4. Further AFP commands...

**Note**: UDP tunnel has not been verified since the I/O refactoring. Previous issues included FPLogin packets dispatching but AFP not responding.

#### EtherTalk Protocol Testing (Direct Ethernet)

EtherTalk mode sends raw AppleTalk frames directly over Ethernet using BPF (Berkeley Packet Filter). This bypasses our UDP tunnel driver entirely and communicates directly with Classic Mac VMs using real AppleTalk over Ethernet.

**Prerequisites**:
- Classic Mac VM configured to use "Ethernet" (not "ClassicShare UDP") in Network control panel
- QEMU/UTM VMs use vmenet interfaces for networking
- macOS host with root privileges (BPF requires sudo or permissions)

**Discover servers via NBP**:
```bash
./.build/debug/csafp talk discover

# Example output:
# Mac7:AFPServer:* (65280.226.254)
```

The address format is `network.node.socket`:
- `65280` = Network number (0xFF00 in hex, typical for EtherTalk)
- `226` = Node number of the server
- `254` = SLS (Server Listening Socket) for AFP

**Test AFP connection**:
```bash
# Connect to discovered server
./.build/debug/csafp --debug afp connect --transport ethertalk vmenet0 \
  --host 65280.226.254 --user Eric --pass password
```

**Capture EtherTalk traffic**:
```bash
# Capture AppleTalk frames on vmenet0
sudo tcpdump -i vmenet0 -w logs/ethertalk_capture.pcap

# Filter for AppleTalk only (EtherType 0x809B or AARP 0x80F3)
sudo tcpdump -i vmenet0 -w logs/ethertalk_capture.pcap 'ether proto 0x809b or ether proto 0x80f3'
```

**Analyze captures**:
```bash
# View with tshark (text mode)
tshark -r logs/ethertalk_capture.pcap -V

# Open with Wireshark for GUI analysis
open logs/ethertalk_capture.pcap
```

**Comparing EtherTalk vs UDP Tunnel**:
EtherTalk mode is useful for debugging because:
1. It bypasses our UDP tunnel driver code entirely
2. If EtherTalk works but UDP doesn't, the bug is in our driver
3. If both fail the same way, the bug is in the Swift AFP/ASP/ATP code

**Current Status**: EtherTalk is fully working - authentication, file reads, and file writes all work correctly. UDP tunnel has separate issues - see "UDP Tunnel Status" section.

#### FSKit Extension Testing (macOS Finder Integration)

The FSKit extension (`ClassicShareFS`) provides native Finder integration for AFP volumes via FSKit. This allows mounting Classic Mac OS AFP shares directly in Finder.

**IMPORTANT Notes**:
1. The extension uses the `csafp://` URL scheme (NOT `afp://`)
2. FSKit mount uses `-F` flag: `mount -F -t <bundle-id> <url> <mountpoint>`
3. After copying a new build to `/Applications/`, you MUST toggle the extension off/on in System Settings
4. Use `/bin/bash -c '...'` for `log` commands to avoid zsh parsing issues

**Build and Install**:
```bash
# Build with Xcode (signing requires development team)
xcodebuild -project ClassicShare.xcodeproj -scheme ClassicShare -configuration Debug build

# Copy to /Applications (replaces existing)
rm -rf /Applications/ClassicShare.app
cp -R ~/Library/Developer/Xcode/DerivedData/ClassicShare-*/Build/Products/Debug/ClassicShare.app /Applications/

# Kill fskit_agent to pick up new extension
pkill -9 fskit_agent

# Verify extension is registered
pluginkit -m -v -i com.retromount.app.fs
```

**Enable Extension** (required after each new build):
1. Open System Settings > General > Login Items & Extensions
2. Find "File System Extensions"
3. Toggle OFF ClassicShare File System (if on)
4. Toggle ON ClassicShare File System
5. The extension UUID changes with each build, so this is required

**Test Server Credentials**:
- TCP/IP Server: `192.168.180.103:548`
- Username: `User`
- Password: `password`

**Verify Server Availability** (bypasses FSKit, tests AFP directly):
```bash
.build/debug/csafp afp connect --host 192.168.180.103 --user User --pass password --command "ls -a"
```

**Mount Command**:
```bash
# Create mount point
mkdir -p /tmp/mnt

# Mount using FSKit (-F flag is critical!)
# URL format: csafp://user:password@host:port/VolumeName
# Use TCP/IP address (192.168.x.x), NOT AppleTalk address (65280.x.x)
mount -F -t com.retromount.app.fs "csafp://User:password@192.168.180.103:548/" /tmp/mnt

# Unmount when done
umount /tmp/mnt
```

**Debugging FSKit Extension**:
```bash
# Stream logs while mounting (use /bin/bash to avoid zsh issues)
/bin/bash -c 'log stream --level debug 2>&1 | grep -iE "fskit|classicshare|retromount" &
LOG_PID=$!
sleep 1
mount -F -t com.retromount.app.fs "csafp://User:password@192.168.180.103:548/" /tmp/mnt 2>&1
sleep 3
kill $LOG_PID 2>/dev/null'

# Check extension entitlements
codesign -d --entitlements - /Applications/ClassicShare.app/Contents/Extensions/ClassicShareFS.appex

# Check Info.plist for URL schemes
plutil -p /Applications/ClassicShare.app/Contents/Extensions/ClassicShareFS.appex/Contents/Info.plist
```

**Common Errors**:
- `mount: Unable to invoke task` (exit 69) - Multiple causes:
  - Extension not enabled in System Settings (toggle it on)
  - UUID mismatch after rebuild (toggle off then on again)
  - Stale mount from previous session - check `mount | grep fskit` and unmount
  - Corrupted FSKit state - logout/login or reboot may be required
- `ExtensionKit error 2` - Stale registration; kill fskit_agent and toggle extension
- `Resource busy` - Volume already mounted or mount point in use
- EISDIR on file open - Fixed: directories can now be "opened" for enumeration
- EINVAL on file read - Check `parentDirectoryID` is set correctly in enumerate()

**Clearing Stale FSKit State**:
```bash
# Check for stale mounts
mount | grep fskit

# Force unmount stale mounts
diskutil unmount force /path/to/stale/mount

# Reset extension registration
pluginkit -e ignore -i com.retromount.app.fs
pluginkit -r /Applications/ClassicShare.app/Contents/Extensions/ClassicShareFS.appex
pkill -9 fskit_agent
sleep 2
pluginkit -a /Applications/ClassicShare.app/Contents/Extensions/ClassicShareFS.appex
pluginkit -e use -i com.retromount.app.fs

# If still failing, try killing all FSKit daemons:
sudo pkill -9 fskitd
sudo pkill -9 pkd
pkill -9 fskit_agent

# If STILL failing (even Apple's ftp extension fails), logout/login is REQUIRED
# FSKit caches state that survives daemon restarts
# Test with: mount -F -t com.apple.fskit.ftp "ftp://ftp.gnu.org/" /tmp/mnt

# Diagnostic: if fskitd logs show "About to get current agent" then connection
# invalidated within ~1-2ms, the state is corrupted. Normal response takes longer.
# Only logout/login fixes this.
```

**When FSKit is Broken - Use CLI Testing**:
When FSKit is in a broken state requiring logout/login, use CLI to test AFP functionality:
```bash
# Verify server connectivity
.build/debug/csafp afp connect --host 192.168.180.103 --user User --pass password --command "ls -a"

# Test file download
.build/debug/csafp afp connect --host 192.168.180.103 --user User --pass password \
  --command "get small_test.txt /tmp/small_test.txt"
cat /tmp/small_test.txt
```

**Current Status**: Directory listing works. File read in progress - recently fixed `parentDirectoryID` issue where enumerate() wasn't setting the parent directory ID on returned items.


---

## CLI Command Structure

The `csafp` CLI uses a subcommand pattern:

```
csafp [--debug] <command> [command-options] <subcommand> [subcommand-options]
```

**Commands:**
- `talk` - AppleTalk network operations
  - `discover` - Discover servers via NBP
  - `resolve <address>` - Resolve AppleTalk address to MAC via AARP
- `afp` - AFP operations
  - `connect` - Connect to an AFP server

**Examples:**
```bash
# Discover AppleTalk servers
csafp talk discover

# Resolve an AppleTalk address
csafp talk resolve 65280.226.254

# Connect via TCP
csafp afp connect --host 192.168.1.100 --user Eric --pass password

# Connect via EtherTalk with debug logging
csafp --debug afp connect --transport ethertalk --host 65280.226.254 \
  --user Eric --pass password
```

---

## Transport Protocols

The `csafp` CLI supports **three different transport protocols** for connecting to AFP servers:

### 1. TCP/DSI (Default)
AFP over TCP/IP using DSI (Data Stream Interface) on port 548.

```bash
# Connect via TCP (default transport)
.build/debug/csafp afp connect --host 192.168.1.100 --user Eric --pass password

# Explicitly specify TCP transport
.build/debug/csafp afp connect --transport tcp --host 192.168.1.100 --user Eric --pass password
```

**Status**: Fully working (authentication, directory listing, file read/write)

### 2. EtherTalk (Raw Ethernet)
Raw AppleTalk frames over Ethernet using BPF (Berkeley Packet Filter). Communicates directly with Classic Mac systems using native AppleTalk.

```bash
# Discover servers via NBP
.build/debug/csafp talk discover

# Connect to discovered server
.build/debug/csafp afp connect --transport ethertalk --host 65280.128.250 \
  --local-node 1 --user Eric --pass password
```

**Status**: Fully working (authentication, directory listing, file read/write)

### 3. UDP Tunnel (Custom Driver)
AppleTalk tunneled over UDP, used with the ClassicShareUDP-Hybrid driver on Classic Mac.

```bash
# Connect via UDP tunnel
.build/debug/csafp afp connect --transport udp --host 0.226.251 --user Eric --pass password
```

**Status**: Experimental, not yet verified after recent I/O refactoring. May have dispatch context issues.

---

## Testing with csafp

### Important: Always Redirect Output

**CRITICAL**: When running csafp commands (especially with `--log-level debug`), ALWAYS redirect stdout/stderr to a file. Debug output can be extremely verbose and will destroy your context window.

```bash
# WRONG - will flood context with debug output
.build/debug/csafp --log-level debug afp connect ...

# CORRECT - redirect to file, check exit status
.build/debug/csafp --log-level debug afp connect ... \
  > /tmp/test.log 2>&1 && echo "SUCCESS" || echo "FAILED"

# Then examine log file if needed
tail -50 /tmp/test.log
grep -i error /tmp/test.log
```

### Common Test Commands

```bash
# Build first
swift build

# Test EtherTalk AFP connection and list directory
.build/debug/csafp --log-level debug afp connect \
  --transport ethertalk --host 65280.226.251 --interface en0 \
  --user Eric --pass password --command "ls" \
  > /tmp/test-ls.log 2>&1 && echo "SUCCESS" || echo "FAILED"

# Test file download
.build/debug/csafp afp connect \
  --transport ethertalk --host 65280.226.251 --interface en0 \
  --user Eric --pass password \
  --command "get SomeFile.txt /tmp/downloaded.txt" \
  > /tmp/test-get.log 2>&1 && echo "SUCCESS" || echo "FAILED"

# Test file upload
.build/debug/csafp afp connect \
  --transport ethertalk --host 65280.226.251 --interface en0 \
  --user Eric --pass password \
  --command "put /tmp/local.txt RemoteFile.txt" \
  > /tmp/test-put.log 2>&1 && echo "SUCCESS" || echo "FAILED"

# Timing test (capture timing info)
{ time .build/debug/csafp afp connect \
  --transport ethertalk --host 65280.226.251 --interface en0 \
  --user Eric --pass password --command "ls" \
  > /tmp/test-timing.log 2>&1 ; } 2>&1 | grep real
```

### Analyzing Debug Logs

```bash
# Count enumerate packets (for performance analysis)
grep -c "enumerate" /tmp/test.log

# Check for errors
grep -i "error\|fail\|timeout" /tmp/test.log

# Check for retries (after implementing retry logic)
grep -i "retry" /tmp/test.log

# View ATP transaction flow
grep "ATP\|TReq\|TResp" /tmp/test.log | head -20
```

### SMB Server Testing

```bash
# Start SMB server pointing to Classic Mac (background, redirect output)
.build/debug/csafp smb serve --afp-host 65280.226.251 --interface en0 \
  > /tmp/smb-server.log 2>&1 &
SMB_PID=$!
echo "SMB server started with PID $SMB_PID"

# Mount in Finder (in another terminal or manually)
# open smb://localhost/share

# When done testing
kill $SMB_PID
```

---

## Current Status and Known Issues

### TCP/DSI Status
**WORKING** - Full AFP functionality over TCP/IP.

### EtherTalk AFP Status (as of 2026-01-10)

**FULLY WORKING** - Authentication, file reads, and file writes all work over EtherTalk. The ASP Write protocol issues have been resolved.

**Test Command**:
```bash
.build/debug/csafp afp connect --transport ethertalk --host 65280.226.254 \
  --local-node 1 --user Eric --pass password
```

**No Helper App Needed**: Raw Ethernet frame access works directly on vmenet virtual interfaces without elevated privileges or a helper application. The vmenet interfaces are virtual network interfaces for VM communication and don't have the same security restrictions as physical hardware.

### Protocol Implementation Notes (Hard-Won Knowledge)

These bugs were discovered by comparing our packets byte-for-byte against working Mac OS 9 traffic captures.

#### 1. AFP Version String Format
Different servers use different version string formats:
- **Classic AppleTalk** (System 7-9 over EtherTalk): `"AFPVersion 2.1"`
- **DSI/TCP** (Mac OS 9 File Sharing over TCP/IP): `"AFP2.1"`

**Critical**: You must use the **exact string the server advertises** in FPLogin. Store the actual string from GetStatus, don't assume a format based on the version number.

#### 2. ATP Control Byte (TReq)
ATP Transaction Request packets should NOT have the EOM (End of Message) bit set:
- Correct: `ctrl = 0x60` (TReq + XO)
- Wrong: `ctrl = 0x70` (TReq + XO + EOM)

The EOM bit is only for TResp (Transaction Response) packets, not TReq.

#### 3. ASP Sequence Numbers
ASP command sequence numbers start at 0, not 1:
- First FPLogin command: `seq = 0`
- Second command: `seq = 1`
- etc.

Use post-increment: return current value, then increment for next call.

#### 4. 2-Way Randnum Password Encryption (Critical!)
The 2-Way Randnum (Two-Way Scrambled) UAM requires the password key to be **shifted left one bit** before use as the DES key. From AFP 2.1 spec:

> "With the Two-Way Scrambled UAM, the key is shifted left one bit (that is, with the 68000 LSL instruction) before it is used, so that the high-order bit is ignored."

```swift
// For 2-Way Randnum: shift each byte left one bit (68000 LSL instruction)
if shiftLeft {
    for i in 0..<keyBytes.count {
        keyBytes[i] = keyBytes[i] << 1
    }
}
```

Example for password "password":
- Original: `70 61 73 73 77 6f 72 64`
- After LSL: `e0 c2 e6 e6 ee de e4 c8`

Regular Randnum Exchange does NOT shift the key - only 2-Way Randnum does.

#### 5. Server UAM Preference Order
The server advertises UAMs but in its own order (typically least secure first):
```
Supported UAMs: ["Cleartxt passwrd", "Randnum exchange", "2-Way Randnum exchange"]
```

Our client uses security-based preference order:
1. **AppleTalk**: 2-Way Randnum → Randnum → Cleartext
2. **DSI/TCP**: Cleartext (fine over local connections) → 2-Way Randnum → Randnum

We check `getMatchingUAM()` against the server's list, but try methods in our preferred order.

#### 6. ASP Write Flow and Event-Driven I/O
The ASP Write flow requires handling WriteContinue requests from the server while simultaneously waiting for the final response. Key implementation details:

- **AsyncStream for WriteContinue**: The dispatcher yields WriteContinue requests via an AsyncStream, allowing the client to await them event-driven (no polling).
- **TaskGroup for concurrent operations**: The write handler uses a TaskGroup with two tasks - one handles WriteContinue requests, the other waits for the final response.
- **BPF provides natural pacing**: The BPF device has a 1ms read timeout, so no additional sleep is needed in the read loop.
- **Error handling**: BPF errors (device closed, read failed) are permanent failures - the dispatcher exits the loop instead of sleeping and retrying.
- **Timeout cancellation**: When a response arrives before timeout, the timeout task is cancelled to avoid resource leaks.

### UDP Tunnel Status

**NOT YET VERIFIED** - The UDP tunnel driver (`ClassicShareUDP-Hybrid`) has not been tested since the event-driven I/O refactoring. Previous issues included FPLogin packets dispatching but AFP not responding. The EtherTalk success confirms the Swift AFP/ASP/ATP code is correct; any remaining issues are specific to the UDP tunnel's dispatch context.

**VLog Implementation** (vlog.h):
- Header-only library, no .c file
- Uses MMIO writes to QEMU virtio console emergency write register
- Scans NuBus slots for "Virtio" device, finds console device (deviceID=3)
- Writes single bytes to register at device+0x108
- Completely interrupt-safe (just memory writes, no File Manager calls)
- Uses subtraction loops for decimal conversion (avoids libgcc division)

---

In every new session, start with "🫡" so I know you read these instructions.
