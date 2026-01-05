# Documentation Index for ClassicShare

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

### ATLK Resource Format

The ATLK resource starts with a header followed by code:

```
Offset  Content
------  -------
0       BRA.S doWrite       ; Jump to LAPWrite handler
2       BRA.S doControl     ; Jump to control handler
4       .word 0             ; Filler
6       .word 8             ; Offset to version info
8       .word 0x0004        ; Major/minor version
10      .word 0x8000        ; Flags
12      .word 0             ; Reserved
14      Pascal string       ; Short version (e.g., "\p0.1")
...     Pascal string       ; Long version/name
```

### LAP Manager Calling Conventions

#### LAPWrite Entry (offset 0)
Called when AppleTalk writes a packet. Registers on entry:
- `A0` = Return address (use `JMP (A0)`, NOT `RTS`!)
- `A1` = WDS (Write Data Structure) pointer, or port-use byte if ENQ
- `A2` = .MPP variables pointer
- `D0.b` = Non-zero if sending ENQs, zero for data packets
- `D1` = Return address for continuing .MPP processing
- `D2.b` = Destination node address

Must preserve: `A4-A6`, `D4-D7`
May clobber: `A0-A3`, `D0-D3`

#### Control Entry (offset 2)
Called for AInstall, AShutdown, AGetInfo, etc. Registers on entry:
- `D0.w` = Command code (1=AInstall, 2=AShutdown, 3=AGetInfo, etc.)
- `D1.l` = Context value (from parameter RAM)
- `D4.l` = Port
- `A0` = Parameter block pointer (pbuff)
- `A1` = Buffer pointer

Returns: `D0` = Error code (0 = success)

#### Control Commands
```c
enum {
    kAInstall    = 1,   // Initialize, allocate resources
    kAShutdown   = 2,   // Cleanup, release resources
    kAGetInfo    = 3,   // Return AInfo structure
    kAGetMCast   = 4,   // Get multicast address
    kASetMCast   = 5,   // Set multicast address
    kADelMCast   = 6,   // Delete multicast address
    kAOpen       = 7,   // Open (usually no-op)
    kAClose      = 8,   // Close
    kAAddNode    = 9,   // Add node address
    kADelNode    = 10,  // Delete node address
    kAGetNodeRef = 11,  // Get node reference
    kAGetStats   = 12,  // Get statistics
    kAResetStats = 13   // Reset statistics
};
```

### Critical: Position-Independent Code

Flat binaries are loaded at arbitrary addresses. All code/data references MUST be PC-relative.

#### LEA Instructions
**WRONG:**
```asm
lea mydata,%a0          ; Absolute address - BREAKS after relocation!
```

**CORRECT:**
```asm
lea mydata(%pc),%a0     ; PC-relative - works at any load address
```

#### JSR to C Functions
68k doesn't support `JSR xxx(PC)`. Use LEA + indirect JSR:

**WRONG:**
```asm
jsr csudpAtlkWrite      ; Absolute address - BREAKS after relocation!
```

**CORRECT:**
```asm
lea csudpAtlkWrite(%pc),%a3
jsr (%a3)               ; Call through register
```

### GCC 68k Calling Conventions

GCC 68k uses **stack-based** calling, NOT register-based like Metrowerks CodeWarrior.

#### Stack Layout (after JSR)
```
0(SP)   = Return address
4(SP)   = First argument
8(SP)   = Second argument
...
```

#### Argument Passing
- All arguments pushed right-to-left on stack
- `char` promoted to 4-byte value (actual byte at offset +3 due to big-endian)
- Return value in `D0` (or `D0/D1` for 64-bit, `A0` for pointers)

#### Example: Bridging LAP Manager Registers to GCC Stack
```asm
doControl:
    movem.l %d1-%d4/%a0-%a2,-(%sp)  ; Save registers

    ; Push args for: short csudpAtlkControl(cmd, ctx, port, buffer, pbuff)
    move.l %a0,-(%sp)       ; pbuff (5th arg)
    move.l %a1,-(%sp)       ; buffer (4th arg)
    move.l %d4,-(%sp)       ; port (3rd arg)
    move.l %d1,-(%sp)       ; ctx (2nd arg)
    ext.l %d0               ; Sign-extend cmd
    move.l %d0,-(%sp)       ; cmd (1st arg)

    lea csudpAtlkControl(%pc),%a3
    jsr (%a3)

    lea 20(%sp),%sp         ; Pop 5 args
    movem.l (%sp)+,%d1-%d4/%a0-%a2
    rts
```

### MacTCP vs OpenTransport

#### The Problem
OpenTransport libraries in Retro68 require CFM (Code Fragment Manager) and C runtime. This is **incompatible** with flat binary code resources using `-nostdlib`.

Symptoms: Linker errors for `errno`, `t_errno`, `__dl__FPv`, `__SLM11VTableDispatch`.

#### The Solution: Use MacTCP API
MacTCP uses Device Manager traps (A-line traps) via `PBControlSync`, NOT CFM. This works from flat binaries.

**Key insight:** OpenTransport provides a MacTCP compatibility layer, so MacTCP-style code works on BOTH:
- Systems with actual MacTCP
- Systems with OpenTransport (via compatibility layer)

#### MacTCP UDP Pattern
```c
#include <MacTCP.h>
#include <Devices.h>

// Open MacTCP driver
ParamBlockRec pb = {0};
pb.ioParam.ioNamePtr = (StringPtr)"\p.IPP";
pb.ioParam.ioPermssn = fsCurPerm;
PBOpenSync(&pb);
short tcpRefNum = pb.ioParam.ioRefNum;

// Create UDP stream
UDPiopb udpPB = {0};
udpPB.ioCRefNum = tcpRefNum;
udpPB.csCode = UDPCreate;
udpPB.csParam.create.rcvBuff = buffer;
udpPB.csParam.create.rcvBuffLen = bufferSize;
udpPB.csParam.create.localPort = 0;  // System assigns
udpPB.csParam.create.notifyProc = NULL;
PBControlSync((ParmBlkPtr)&udpPB);
StreamPtr udpStream = udpPB.udpStream;

// Send UDP packet
udpPB.csCode = UDPWrite;
udpPB.udpStream = udpStream;
udpPB.csParam.send.remoteHost = destIP;
udpPB.csParam.send.remotePort = 1029;
udpPB.csParam.send.wdsPtr = (Ptr)wds;
udpPB.csParam.send.checkSum = 1;
PBControlSync((ParmBlkPtr)&udpPB);

// Release UDP stream
udpPB.csCode = UDPRelease;
PBControlSync((ParmBlkPtr)&udpPB);
```

### CMakeLists.txt Configuration

```cmake
# ATLK uses MacTCP API (Device Manager traps), only needs Interface for types
target_link_libraries(ClassicShareUDP_ATLK Interface)

set_target_properties(ClassicShareUDP_ATLK PROPERTIES
    OUTPUT_NAME ClassicShareUDP_ATLK.flt
    LINK_FLAGS "-Wl,--mac-flat -nostdlib")

# C file needs -mpcrel for position-independent code
set_source_files_properties(classicshare_udp_atlk.c PROPERTIES
    COMPILE_FLAGS "-ffunction-sections -mcpu=68020 -O2 -fPIC -mpcrel")

# Assembly uses explicit PC-relative where needed
set_source_files_properties(classicshare_udp_atlk_entry.s PROPERTIES
    COMPILE_FLAGS "-mcpu=68020")
```

### Common Errors and Fixes

#### Address Error (crash at odd address)
- **Cause:** Word/long access at odd address, or PC jumped to odd address
- **Likely fix:** Check for non-PC-relative JSR/LEA instructions

#### Linker errors: errno, t_errno, __dl__FPv
- **Cause:** OpenTransport libraries require CFM runtime
- **Fix:** Use MacTCP API instead (Device Manager traps work from flat binaries)

#### Branch out of range
- **Cause:** `BRA.S` or `BEQ.S` target too far (±127 bytes)
- **Fix:** Use `BRA` or `BEQ` (long form) instead

#### Function not found at runtime
- **Cause:** Absolute JSR to symbol that relocated
- **Fix:** Use `LEA symbol(%pc),%an` then `JSR (%an)`

### LAP Manager Entry Points

The LAP Manager lives at low-memory global `$B18` (LAPMgrPtr). Call it via:
```asm
move.l $B18,%a1
jsr 2(%a1)          ; Offset 2 = command dispatch
```

Key commands (in D0):
- `2` = LWrtInsert (install LAPWrite hook)
- `3` = LWrtRemove (remove LAPWrite hook)
- `1` = LRdDispatch (dispatch received packet)

### AInfo Structure (returned by AGetInfo)

```c
struct AInfo {
    short version;      // Must be 3
    short size;         // sizeof(AInfo)
    long speed;         // Link speed in bits/sec
    char bandwidth;     // Bandwidth class
    char pad1, pad2, pad3;
    char flags;         // Feature flags
    char laplen;        // LAP address length (1 for LocalTalk-style)
    char linkaddr[6];   // Hardware address
    short maxnodes;     // Max nodes supported (1 for single-node)
};
```

### ReadPacket/ReadRest Protocol

When LAP Manager dispatches a received packet, it expects ReadPacket/ReadRest routines:

```asm
Read:
    bra.s ReadPacket    ; Offset 0
    bra.s ReadRest      ; Offset 2

; ReadPacket: Called to read packet data
; Entry: D3 = bytes to read, A3 = destination buffer
; Exit: D1 = bytes remaining, A3 advanced by bytes read, Z flag set if done

; ReadRest: Called to read remaining data
; Entry: D3 = bytes to read, A3 = destination buffer
; Exit: D3 = delta (requested - actual), A3 advanced
```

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

1. Build with `make` in `ClassicShareUDP/build-m68k/`
2. Copy `ClassicShareUDP.dsk` to emulator or real Mac
3. Install the ADEV in Extensions folder
4. Restart and check Network control panel
5. If it appears without crashing, the basic structure is correct
6. Select it and verify no Address Error occurs


In every new session, say "I have read your instructions and am ready to help"
