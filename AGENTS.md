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
- `Documentation/AppleTalk/AppleTalk_Filing_Protocol_Version_2.1.txt` is from the AppleShare 3.0 Developer’s Kit.
- `Documentation/Inside Macintosh/Devices/Device_Manager.txt` references many Inside Macintosh chapters (Resource Manager, Queue Utilities, Slot Manager, Start Manager, Finder Interface, etc.).
- `Documentation/Inside Macintosh/Networking/Multinode_Architecture.txt` references DDP, NBP, AEP, LAP Manager, and Inside AppleTalk for detailed specs.
- `Documentation/AppleTalk/IEEE_802_2_1998.txt` is the IEEE LLC (802.2) standard.
- The Apple guide chapters (AFP/ASP/ATP/NBP/LAP/DDP/ZIP) are workstation-side APIs; Inside AppleTalk has detailed protocol specs.
