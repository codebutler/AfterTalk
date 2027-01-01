# AfterTalk Classic Mac OS Reverse Engineering Vault — Master Index

These pages describe what we found in Apple's and other vendors' own software. The programs themselves
are not in this repository. Paths such as `extracted/` and `disassembly/` are in a folder outside it,
`~/AfterTalkRE/` by default.

## Shared Tooling & References
- **Apple Universal Interfaces 3.4.2 Headers (444 files, LF-normalized):** `headers/UniversalInterfaces3.4.2/CIncludes/` & `RIncludes/`
- **Classic Mac / MacBinary / Resource Fork / NDIF Extractor:** `scripts/mac_unpack.py`
- **Ghidra 11.3.2 Headless Wrapper (Sandboxed in Docker `aftertalk-ghidra:11.3.2`, `--network=none`, JDK 21, 3 GB heap cap):** `scripts/ghidra_headless.sh`
- **Ghidra Scripts:** `scripts/SeedMac68k.py` (uses `68000:BE:32:mac` A-line trap spec), `scripts/ScanProtocolMarkers.py`, `scripts/DecompileTargets.py`

## Workstream Status

| # | Workstream | Priority | Status | Analysis Report | Extracted Dir | Disassembly Dir |
| :-: | :--- | :--- | :--- | :--- | :--- | :--- |
| 01 | `01-ana-ard` (Apple Network Assistant & ARD 1.0/1.2) | Priority 1 (Unblocks #127) | **Complete** | [01-ana-ard.md](./01-ana-ard.md) | `extracted/01-ana-ard/` | `disassembly/01-ana-ard/` |
| 02 | `02-timelord-interpoll-macip` (TimeLord, InterPoll, AIR, MacIP, MacTCP) | Priority 1 (Quick Win) | **Complete** | [02-timelord-interpoll-macip.md](./02-timelord-interpoll-macip.md) | `extracted/02-timelord-interpoll-macip/` | `disassembly/02-timelord-interpoll-macip/` |
| 03 | `03-arap` (ARA 3.0/3.0.2/3.1.3 Client/Server, Toolkit, CCLs) | Priority 1 | **Complete** | [03-arap.md](./03-arap.md) | `extracted/03-arap/` | `disassembly/03-arap/` |
| 04 | `04-ppc-eppc` (7.6.1/8.1/9.2.2 PPC Toolbox & `eppc://` TCP 3031) | Priority 1/2 | **Complete** | [04-ppc-eppc.md](./04-ppc-eppc.md) | `extracted/04-ppc-eppc/` | `disassembly/04-ppc-eppc/` |
| 05 | `05-printers` (ImageWriter/LQ, DeskWriter, StyleWriter/GrayShare, LW8/LPR) | Priority 1 | **Complete** | [05-printers.md](./05-printers.md) | `extracted/05-printers/` | `disassembly/05-printers/` |
| 06 | `06-afp-appleshare` (AppleShare 3.7.4–3.9.4, ASIP 5.x/6.x, Attention, `FPChangePassword`) | Priority 1 | **Complete** | [06-afp-appleshare.md](./06-afp-appleshare.md) | `extracted/06-afp-appleshare/` | `disassembly/06-afp-appleshare/` |
| 07 | `07-netboot-slp` (NetBoot 2.0 Mac OS ROM/HD/Admin + 8.6/9.2.2 SLP) | Priority 2 | **Complete** | [07-netboot-slp.md](./07-netboot-slp.md) | `extracted/07-netboot-slp/` | `disassembly/07-netboot-slp/` |
| 08 | `08-archives-media` (StuffIt 4.5/5.5/7 + Disk Copy 4.2/6.3.x) | Priority 1 | **Complete** | [08-archives-media.md](./08-archives-media.md) | `extracted/08-archives-media/` | `disassembly/08-archives-media/` |
| 09 | `09-appletalk-core-aurp` (Wave 2: OpenTransport AppleTalk, `.MPP`/`.ATP`/`.XPP`/`.DSP` ADSP/ASP/AARP/DDP, AIR 3.0.1 AURP) | Wave 2 (Existing Core) | **Complete** | [09-appletalk-core-aurp.md](./09-appletalk-core-aurp.md) | `extracted/09-appletalk-core-aurp/` | `disassembly/09-appletalk-core-aurp/` |
| 10 | `10-utilities-dcmp-media` (Wave 2: System 7/8/9 `dcmp 0/1/2/3`, PICT, `snd `, `styl`, Icons, ResourceFork) | Wave 2 (Existing Core) | **Complete** | [10-utilities-dcmp-media.md](./10-utilities-dcmp-media.md) | `extracted/10-utilities-dcmp-media/` | `disassembly/10-utilities-dcmp-media/` |
| 11 | `11-timbuktu` (Farallon/Netopia Timbuktu Pro: NBP, ATP/UDP 407, ADSP/TCP, 2-pass DES Auth, QDC/QDP Framebuffer, Input, FlashNotes) | Priority 1 (Issue #162) | **Complete** | [11-timbuktu.md](./11-timbuktu.md) | `extracted/11-timbuktu/` | `disassembly/11-timbuktu/` |
