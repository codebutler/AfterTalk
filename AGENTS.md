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

### Current Driver Implementation

The active ClassicShare UDP driver is in `ClassicShareUDP-Hybrid/driver/`:
- `atlk.c` - Main ATLK driver implementation with UDP tunneling
- `adev.c` - ADEV control panel component
- Build outputs go to `ClassicShareUDP-Hybrid/build-m68k/`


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
