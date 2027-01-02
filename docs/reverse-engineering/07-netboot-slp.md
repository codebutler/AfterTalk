# Workstream 07 (`07-netboot-slp`): Classic Mac NetBoot 2.0 & Mac OS 9.2.2 SLPv1/v2 Network Browser — Binary Reverse Engineering Analysis

**Campaign:** AfterTalk Classic Mac OS Reverse Engineering — Priority 2 (`#85` / PR #119 Classic Mac NetBoot 2.0 Server; `#92` / PR #100 SLPv1/v2 Network Browser)  
**Target Codebase Diffed (Read-Only):**
- `Sources/NetBootServer/` (`BOOTPWire.swift`, `BSDPServer.swift`, `TFTPWire.swift`, `TFTPServer.swift`, `NetBootImageManager.swift`)
- `Sources/AppleTalkCore/SLP/` (`SLPProtocol.swift`, `SLPCodec.swift`, `SLPServiceURL.swift`, `SLPServiceResponder.swift`, `SLPServiceAgent.swift`, `SLPUserAgent.swift`)
- `Sources/AFPServer/AFPServerVolume.swift` (cross-checked for `.LANDisk` `'dimg'` FinderInfo requirement)

**Vault Artifacts:**
- Extracted binaries/PDFs/plists: `~/AfterTalkRE/extracted/07-netboot-slp/`
- Ghidra project: `~/AfterTalkRE/ghidra_projects/07-netboot-slp/netboot_slp.gpr`
- Decompiled C / disassembly / strings / CHRP scripts: `~/AfterTalkRE/disassembly/07-netboot-slp/`

---

## 1. Analyzed Binaries, ROMs, Plists & Documentation Inventory

All binaries were extracted read-only from:
- `691-3024-Mac_OS_X_Server_10.0_Disc_4_-_Netboot_.iso` (Mac OS X Server 10.0 NetBoot 2.0, May 2001)
- `NetBoot9.dmg_.zip` (`NetBoot for Mac OS 9`, Mac OS X Server 10.2 / Mac OS 9.2.2, Sep 2002)
- `macos-922-uni.zip` (`Mac OS 9.2.2` Universal Install CD, Apr 2002)

| Artifact | Source Media / Path | Version (`vers` / `STR`) | Format / Arch | Data Fork / Rsrc Fork | SHA-256 (Data Fork / File) | Key Symbols / Offsets Analyzed |
|---|---|---|---|---|---|---|
| `Mac OS ROM` (NetBoot 2.0) | Disc 4 `NetBoot.pax.gz` & `NetBoot HD.img` | `Mac OS ROM 7.8.1`, `v2=1.0` | CHRP-BOOT + PPC ELF + LZSS parcels | 3,789,492 B / 1,465,700 B | `306c72367628df21b350395bd32fe3371662034d716b57b5877eb62b1b67924f` | `<CHRP-BOOT>` (`0x0..0x3730`), `elf-offset=0x5000`, `elf-size=0x15EE8`, `parcels-offset=0x1AEE8` |
| `MacOS_NB2_2001.elf` | Sliced from NetBoot 2.0 `Mac OS ROM` `@ 0x5000` | — | 32-bit MSB PPC ELF | 89,832 B / 0 B | `01aaba7a9e30af8b4a8835e9d6eb230d6afa21e9fb25cc5379ff6f2759cfd1d5` | Identical BOOTP/DHCP/BSDP tag parser strings (`0x15339..0x15D59`) |
| `Mac OS ROM` (NetBoot 9) | `NetBoot9.dmg` `NetBoot.pax.gz` (Sep 2002) | `Mac OS ROM 9.6.1`, `v2=1.0` | CHRP-BOOT + PPC ELF + LZSS parcels | 2,796,422 B / 614,655 B | `2d8c6657afbe92de9c97f2ce628758d108bdc6980d6b3365359b12cdc5d0ae18` | `elf-offset=0x5000`, `elf-size=0x17008`, `parcels-offset=0x1C008`, 4 MB LZSS ROM `@ 0x3450C` |
| `MacOS_NB9_2002.elf` | Sliced from NetBoot 9 `Mac OS ROM` `@ 0x5000` | — | 32-bit MSB PPC ELF | 94,216 B / 0 B | `7bae09213870951f44c11b77d915888248e3c5d0247de5c2ca41824cb560c524` | `FUN_0020c788` (`TakeApartFilenameTags`), `FUN_0020c980` (BOOTP/DHCP/BSDP tag parser), `FUN_0020d234` (`/chosen` reader & `AAPL,LANDiskInfo` builder) |
| `LANDisk_922.pef` | Decompressed 4 MB LZSS ROM parcel `@ 0xC2140` | `.LANDisk` driver | PPC PEF (`Joy!peff`), unstripped | 30,951 B / 0 B | `0256a4fed70746a3dac3a7baaeea5b9593835bdfa2e39a97bfe5673ae7305097` | `.RegistryGetLANDiskInfo @ 0x1000024c`, `.InitCOWShadowMap @ 0x10001ab4`, `.GetSession @ 0x10001c54`, `.OpenImageFile @ 0x10001f08`, `.LANDiskNew @ 0x10002034`, `.afp_login @ 0x10002840`, `.afp_open_file @ 0x10002b28`, `.afp_get_filetype @ 0x1000318c` |
| `NetBoot Desktop Admin` | Disc 4 (2001) & `NetBoot9.dmg` (2002) | `v1=1.2` (2001) | PPC PEF (`Joy!peff`), full C++ symbols | 729,882 B / 25,877 B | `9fb3921bfc2addc99efc2b70aaed958c869e55a44ecf0ddfb5a88f873612229a` | `.CopyAFPPath @ 0x100795e8`, `.DecodeDHCP_Tags @ 0x1007980c`, `.FillInBootInfoRecFromBootPacket @ 0x10079cc0`, `.ConvertAFPPathToPartialPathString @ 0x1007a438`, `.ResizeCheckDiskImageHeader @ 0x1007f578`, Apple sample BOOTP packet `@ 0xB0CF0` |
| `Startup Disk` | `NetBoot9.dmg` Mac OS 9.2.2 `Control Panels` | `v1=9.2.6`, `v2=1.0` | PPC PEF (`Joy!peff`) | 132,813 B / 45,952 B | `48e084dd0b6525a9abf55c56cb61a1e460264b2c45c60de9f1542f2dbf522a38` | `FUN_1001a174` (BSDP DHCP reply parser), `FUN_1001a278` (Option 43 sub-options 1/4/8/9 parser), `FUN_1001b5d4` (BSDP `LIST` builder), `FUN_1001b7cc` (BSDP `SELECT` builder) |
| `shp` | Disc 4 `NetBoot.pkg/Contents/Resources/shp` | — | OS X Mach-O PPC (stabs symbols) | 83,136 B / 0 B | `c8e5268848141bf5e6678248f349d498f390700cea577f0c26a56b117ed029bf` | `_create_netboot_sharepoints @ 0x3c24`, `NetBootSP%d` sharepoint setup |
| `NetBoot Extension` | `NetBoot9.dmg` Mac OS 9.2.2 `Extensions` | `v1=1.1`, `v2=1.0` | 68k resource-only (`INIT`/`proc`/`ofvi`) | 0 B / 5,701 B | `e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855` | `INIT 1000`, `INIT 1001`, `proc 1000` (Shutdown Fixer), `proc 1001` (`.LANDisk` idle Fixer), `ofvi 128` |
| `NBImageInfo.plist` | `NetBoot9.dmg` `NetBoot.pkg/Contents/Resources/` | `MacOS92Default` | XML Plist v0.9 | 565 B | `61dc1823fd99bec0ff25a309ab2576f569bc245f2e188e945c3773088f8608ee` | Classic `.nbi` schema (`Type=Classic`, `SharedImage`, `PrivateImage`, `BootFile`, `Index=100`) |
| `About NetBoot 2.0.pdf` / `About NetBoot.pdf` | Disc 4 (2001) & `NetBoot9.dmg` (2002) | v1.2 (2001) / 2002 | PDF | 2,614 B / 79,632 B | `360f64ca...` / `77aa098b...` | NetBoot 1.0 vs NetBoot 2.0 DHCP/OF requirements; default login `NBUser`/`netboot` |
| `SLPPlugin` | `NetBoot9.dmg` & Disc 4 `Extensions` | `v1=1.1.5`, `v2=1.0` | PPC PEF (`Joy!peff`), full C++ symbols | 214,855 B / 3,264 B | `7825779833eb637e62d91733655e0d4b191b520b9c95a9bdb9818cec76c48516` | `.FillOutSLPv2Header @ 0x10003f14`, `.PassesSLPSanityCheck @ 0x10003fa0`, `.MakeNewServiceRequest @ 0x10002d5c`, `.MakeDiscoveryRequest @ 0x100032c4`, `.SendMulticastMessage @ 0x1000e910`, `.SetUpAndStartLookupThreads @ 0x1001d598`, `.SetUpRegDereg @ 0x1001dd44`, `.ParseOutScopesFromServiceAdvertisement @ 0x1001bad0`, `SLPP 128` defaults, `STR# 128` |
| `NSL UI Library` | `NetBoot9.dmg` Mac OS 9.2.2 `Extensions` | `v1=1.1.3`, `v2=1.0` | PPC PEF (`Joy!peff`), full C++ symbols | 602,228 B / 52,213 B | `9d86d564250714be4b4ebc991dd210afffa08fa5b16dddddde62cf539450dfed` | `.MakeURLListNameFromURL @ 0x10012f6c`, `.ServiceInDefaultIconList @ 0x100043a0`, `.SetListOfServiceTypes @ 0x10004a44` |
| `Network Browser` | `NetBoot9.dmg` Mac OS 9.2.2 `Applications` | `v1=2.0`, `v2=1.0` | PPC PEF + 68k `CODE` | 86,130 B / 25,754 B | `2d16e123361624538e2c818aff0041bb1cbb7c52407dfbc17064481e005c3ada` | `STR# 132` (`x-nsl_neighborhood://`), `OpenAFPVolumeNavigationPanel`, `NewAFPURL` |
| `NBP Plugin` | `NetBoot9.dmg` Mac OS 9.2.2 `Extensions` | `v1=1.1.3`, `v2=1.0` | PPC PEF (`Joy!peff`), full C++ symbols | 29,971 B / 1,649 B | `4b41db0d75f00e309a7e129e451df98ea577aef7ddc4531e55980030c905090b` | `.StartNewServicesLookup @ 0x100013c8`, `.ProcessResults @ 0x100019fc`, `.MakeGenericNBPURL @ 0x10002790` |
| `SLP Flag` | `NetBoot9.dmg` Mac OS 9.2.2 `Extensions` | `v1=2.2`, `v2=1.0` | PPC PEF (`Joy!peff`) | 19,417 B / 3,203 B | `c917775b0d50702b9e54d2c08ff8780862b4ee394db62b826ffa45c635a30cb9` | Macintosh Manager 2.2 `workstation` NSL/SLP helper |

*(Also hashed before cleanup: Disc 4 `NetBoot HD.img` `3585744b...`, `NetBoot9` `NetBoot HD.img` `2755bcf5...`, `Applications HD.img` `fa876222...`.)*

---

## 2. Classic Mac NetBoot 1.0 & 2.0 (BSDP) — Verified Wire Format & Runtime Behavior

### 2.1 End-to-End Boot Architecture (Open Firmware → `Mac OS ROM` → `.LANDisk`)
Decompiling `Startup Disk 9.2.6`, `Mac OS ROM 9.6.1` (`MacOS_NB9_2002.elf`), `.LANDisk` (`LANDisk_922.pef`), and `NetBoot Desktop Admin 1.2` establishes the exact three-stage boot flow:

1. **Stage 1 — Open Firmware / `Startup Disk` BSDP (`AAPLBSDPC`):**
   - `Startup Disk` (`FUN_1001b5d4` @ `0x1001b5d4`, `FUN_1001b7cc` @ `0x1001b7cc`) and New World Open Firmware send `DHCPINFORM` (Option 53 = `8`) to UDP port 67 with:
     - Option 55 (`Parameter Request List`): `[43, 60]`
     - Option 57 (`Max Message Size`): `1500` (`0x05DC`)
     - Option 60 (`Vendor Class ID`): `"AAPLBSDPC/ppc/<model>"`
     - Option 43 (`Vendor Specific Information`):
       - Sub-option `1` (`messageType`): `1` (`LIST`) or `2` (`SELECT`)
       - Sub-option `2` (`version`): `0x0101` (v1.1) — or `0x0000` + zero-length sub-option `10` (`netBoot1Firmware`) on NetBoot 1.x firmware
       - Sub-option `5` (`replyPort`): 2B BE ephemeral UDP port (overrides port 68)
       - On `SELECT`: Sub-option `3` (`serverIdentifier`, 4B IPv4) and Sub-option `8` (`selectedBootImageID`, 4B BE `BSDPImageID`)
   - In `Startup Disk` (`FUN_1001a174` @ `0x1001a174`, `FUN_1001a278` @ `0x1001a278`), the BSDP reply parser verifies Option 53 == `5` (`DHCPACK`), extracts Option 54 (`serverIdentifier`), and parses Option 43 sub-options `1` (`messageType`), `4` (`serverPriority`, 2B BE), `8` (`selectedBootImageID`, 4B BE), and `9` (`bootImageList`: `[4B BE imageID][1B nameLen][UTF-8 name]`, converted to MacRoman via `TECConvertText`).
   - **Important `Startup Disk` Option 43 chunking quirk (`FUN_1001a174` line 77):** `Startup Disk` invokes `FUN_1001a278` **independently for each Option 43 TLV** without RFC 3396 pre-concatenation. Therefore, if multiple Option 43 TLVs are emitted when the Boot Image List exceeds 255 bytes, **each Option 43 chunk MUST contain complete BSDP sub-options** (never split a sub-option 9 entry across a raw 255-byte boundary!).
   - Open Firmware downloads the `file` path (`Mac OS ROM`) from `siaddr` via TFTP, stores the `BOOTP` reply in `/chosen/bootp-response` (NetBoot 1.0) **OR** stores the LAN DHCP ACK in `/chosen/dhcp-response` and the BSDP `SELECT` ACK in `/chosen/bsdp-response` (NetBoot 2.0), and executes `<CHRP-BOOT>` → `MacOS.elf`.

2. **Stage 2 — `Mac OS ROM` (`MacOS_NB9_2002.elf` `FUN_0020d234` & `FUN_0020c980`):**
   - `FUN_0020d234` (`0x0020d234`) reads `/chosen/bootp-response`, or if absent, reads **both** `/chosen/dhcp-response` and `/chosen/bsdp-response`. It verifies the RFC 2132 magic cookie `0x63825363` at offset `236` (`0xEC`) on both packets.
   - It then calls `FUN_0020c980` (`0x0020c980`), walking **TOP-LEVEL DHCP options** starting at offset `240` (`0xF0`) of `bootp-response` / `dhcp-response`. Upon hitting `0xFF` (`DHCP_TAG_END`), if `bsdp-response` exists, it prints `"  BSDP packet detected.  Processing ..."` and switches its cursor directly to offset `240` (`0xF0`) of `bsdp-response` to continue parsing **TOP-LEVEL DHCP options**!
   - **CRITICAL FINDING:** Neither `Mac OS ROM 7.8.1` (2001) nor `Mac OS ROM 9.6.1` (2002) **ever parses Option 43 (`0x2B`) or Option 17 (`root-path`)**! Option 43 is logged as `"Processing a tag (43, length: ...) we do not care about"`! Option 17 (`afp://...`) and BSDP Option 43 sub-options `128`/`129`/`130` are **Mac OS X (`kind = 1/2`) ONLY**!
   - For **Classic Mac OS 9 (`kind = 0`)**, `Mac OS ROM` requires **TOP-LEVEL DHCP options `230–239` (`0xE6–0xEF`)** in **both** NetBoot 1.0 (`bootp-response`) **and** NetBoot 2.0 BSDP `SELECT` ACK (`bsdp-response`)! If none of tags `234`/`235`/`236` are found at top-level, `Mac OS ROM` prints `"No network files located. LANDiskInfo property not created."` and **fails to boot**.

### 2.2 Exact Top-Level DHCP Options `230–239` (`0xE6–0xEF`) — Verified from `MacOS_NB9_2002.elf` (`FUN_0020c980`) & `NetBoot Desktop Admin` (`DecodeDHCP_Tags @ 0x1007980c`)

| Tag | Hex | Exact Apple Name (`Mac OS ROM` & `NetBoot Desktop Admin`) | Exact Wire Format & Semantics |
|---|---|---|---|
| **1** | `0x01` | `DHCP_TAG_SUBNET_MASK` | 4B IPv4 -> `/chosen/AAPL,bootp-subnet-mask` |
| **3** | `0x03` | `DHCP_TAG_ROUTER_ADDR` | 4*N B IPv4 list -> `/chosen/AAPL,bootp-routers` |
| **6** | `0x06` | `DHCP_TAG_DOMAIN_NAMESERVER` | 4*N B IPv4 list -> `/chosen/AAPL,bootp-domain-nameservers` |
| **12** | `0x0C` | `DHCP_TAG_CLIENT_HOSTNAME` | ASCII string (max 63B) -> `/chosen/AAPL,MacOSMachineName` |
| **230** | `0xE6` | `DHCP_TAG_SERVER_VERS` | 4B BE `UInt32` (value `0x00000000` in Apple's reference packet `@ 0xB0CF0`) |
| **231** | `0xE7` | `DHCP_TAG_SERVER_INFO` | Server info payload (recognized & logged by `Mac OS ROM` and `NetBoot Desktop Admin`) |
| **232** | `0xE8` | `DHCP_TAG_USER_NAME` | **ASCII AFP username** (max 31 chars; `Mac OS ROM` copies `[tagLen][bytes]` as Pascal string into `local_88`, max `0x20` bytes total; e.g. `"macnc000"`) |
| **233** | `0xE9` | `DHCP_TAG_PASSWORD` | **ASCII AFP password** (max **8 bytes**, zero-padded in 8B C buffer `auStack_60`; e.g. `"testing2"`) |
| **234** | `0xEA` | `DHCP_TAG_SSW_BOOT` / `DHCP_TAG_SSW_BOOT_VOL` | **Binary `AFPImagePath`** for slot 0 (`BOOT volume`, e.g. `NetBoot HD.img`; sets `hasShadow = 0`, mask `|= 1`) |
| **235** | `0xEB` | `DHCP_TAG_SSW_PRIVATE` / `DHCP_TAG_SSW_SECONDARY` | **Binary `AFPImagePath`** for slot 1 (`PRIVATE (extra) volume`, e.g. `Applications HD.img`; sets `hasShadow = 0`, mask `|= 2`) |
| **236** | `0xEC` | `DHCP_TAG_VM_FILE` / `DHCP_TAG_SSW_VM_FILE` | **Binary `AFPImagePath`** for slot 2 (`PAGING volume`; sets `hasShadow = 0`, mask `|= 4`) |
| **237** | `0xED` | `DHCP_TAG_MACOS_MACHINE_NAME` | **ASCII machine name** (max 63B -> `/chosen/AAPL,MacOSMachineName`, shares handler with Option 12; e.g. `"Mac NC #1"`) |
| **238** | `0xEE` | `DHCP_TAG_SSW_SHADOW_BOOT` / `DHCP_TAG_SSW_SHADOW_SYSTEM` | **Binary `AFPImagePath`** for slot 0 writable COW shadow `.img` (sets slot 0 `hasShadow = 1`!) |
| **239** | `0xEF` | `DHCP_TAG_SSW_SHADOW_PRIVATE` | **Binary `AFPImagePath`** for slot 1 writable COW shadow `.img` (sets slot 1 `hasShadow = 1`!) |

### 2.3 Exact Binary `AFPImagePath` Layout (Tags `234`, `235`, `236`, `238`, `239`)
Independently confirmed by three Apple binaries:
1. `MacOS_NB9_2002.elf` `FUN_0020c788` (`TakeApartFilenameTags`, `0x0020c7b8`–`0x0020c8a0`)
2. `NetBoot_Desktop_Admin_2001.pef` `.CopyAFPPath__FPvP12AFPImagePath` (`0x100795e8`)
3. Apple's hardcoded reference BOOTP packet inside `NetBoot_Desktop_Admin_2001.pef` at file offset `0xB0CF0` (`ea 19 11 c9 16 58 02 24 06 4e 43 52 6f 6f 74 00 00 00 02 02 06 53 68 61 72 65 64`)

```text
Offset    Size   Field         Description
------    ----   -----         -----------
+0        4      serverIP      4-byte IPv4 address in network byte order (NO leading 0x00 byte!)
+4        2      serverPort    2-byte big-endian TCP port (0x0224 = 548)
+6        1      volNameLen    1-byte Pascal length of AFP volume name (V <= 27; clamped to 0x1C w/ len byte)
+7        V      volName       V bytes MacRoman/ASCII AFP volume name (e.g. "NetBootSP0")
+7+V      4      directoryID   4-byte big-endian AFP DirID (0x00000002 = volume root)
+11+V     1      pathType      1-byte AFP PathType = 0x02 (kFPLongName; skipped by TakeApartFilenameTags,
                               present in Apple's reference packet at +11+V!)
+12+V     1      pathLen       1-byte length P of NUL-separated path string
+13+V     P      pathBytes     P bytes of NUL-separated AFP path components (e.g. "Images\0NetBoot HD.img")
```

### 2.4 Stage 3 — `.LANDisk` (`LANDisk_922.pef`) AFP Mount, Auth & Shadow Expectations
Decompiling `LANDisk_922.pef` (extracted from the 4 MB LZSS ROM parcel of `Mac OS ROM 9.6.1`) reveals four mandatory server invariants:

1. **Mandatory AFP UAM `"Cleartxt Passwrd"` & AFP Version `"AFP2.2"` (`.afp_login @ 0x10002840` & `MacOS_NB9_2002.elf` `FUN_0020c980`):**
   - `Mac OS ROM` (`0x1064DB`) **unconditionally** populates every `AAPL,LANDiskInfo` entry's UAM field with Pascal string `"\x10Cleartxt Passwrd"`, username from tag `232`, and 8-byte password from tag `233`.
   - `.LANDisk` (`afp_login`) connects directly to **hardcoded TCP port `548` (`0x0224`)**, sends `DSIOpenSession` (clamping `kRequestQuanta` to `0x8000` = 32 KiB), skips `FPGetSrvrInfo`, and sends `FPLogin(version="AFP2.2", uam="Cleartxt Passwrd", user, pad, 8B_password)`.
   - It **never** attempts `"No User Authent"`. If the NetBoot AFP server only advertises `"No User Authent"` (as AfterTalk currently does when `afpUsername` is empty!), `.LANDisk` login **always fails**.
2. **Mandatory HFS File Type `'dimg'` (`0x64696D67`) on BOTH Shared & Shadow `.img` Files (`.OpenImageFile @ 0x10001f08`, `.afp_get_filetype @ 0x1000318c`):**
   - After `FPOpenVol` (`0x18`) and `FPOpenFork` (`0x1A`, data fork, `dirID=2`, access mode `1` RO for shared or `3` RW for shadow), `.LANDisk` calls `FPGetForkParms` (`0x0E`) with FinderInfo bitmap (`0x0020`) and checks `fileType == 0x64696D67` (`'dimg'`).
   - If the file type is anything else (e.g. `0x00000000` on a newly created sparse `shadow.img` without `com.apple.FinderInfo` / AppleDouble!), `.LANDisk` **immediately closes the fork and returns `-1`, aborting boot**.
3. **Copy-on-Write (COW) Shadow Architecture (`.InitCOWShadowMap @ 0x10001ab4`, `.LANDiskNew @ 0x10002034`):**
   - When `hasShadow == 1` (tag `238` / `239` provided), `.LANDisk` opens the shared boot `.img` **read-only (`mode=1`)** and the shadow `.img` **read-write (`mode=3`)** over a **single shared AFP session** (both must reside on the same AFP server IP, as `GetSession` only permits one active session entry!).
   - It partitions the disk into **128 KiB (`0x20000`) bands** (max 65,534 bands) with a 1-bit-per-512B-sector dirty bitmap, lazily mapping dirty bands into the writable shadow `.img` via `afp_write` / `afp_set_filesize`.
   - When `hasShadow == 0`, `.LANDisk` tries `mode=3` (RW) first and falls back to `mode=1` (RO, setting write-protect bit `0x80`).
4. **Classic `.nbi` `NBImageInfo.plist` Format (`MacOS92Default.nbi/NBImageInfo.plist`):**
   - Apple's official Classic Mac OS 9 `.nbi` plist uses **`SharedImage`** (`"NetBoot HD.img"`), **`PrivateImage`** (`"Applications HD.img"`), **`BootFile`** (`"Mac OS ROM"`), and **`Type`** (`"Classic"`) — **NOT** `RootPath` (which is Mac OS X only)!
5. **TFTP `OACK` (`blksize` / `tsize` / `timeout`) Behavior:**
   - TFTP transfer of `Mac OS ROM` (`2.79 MB`–`3.79 MB`) is performed by Apple New World Open Firmware BootROM (prior to executing `<CHRP-BOOT>`). Open Firmware requests `octet` mode with `blksize` (typically `1432`–`1468`, or plain RFC 1350 512B without options on early BootROMs) and `tsize="0"`. AfterTalk's `TFTPWire.swift` / `TFTPServer.swift` (`OACK` -> `ACK(0)` when options present, immediate `DATA(1)` when absent, `blksize` clamped to `1468`, decimal `tsize`, exact `timeout` echo, ephemeral TID sockets, leading `/` normalization, space-preserving paths) matches Open Firmware requirements.

### 2.5 A TCP Checksum of `0xFFFF` Stops the Start-up Code (Live Finding)
When a computed TCP checksum is zero, Linux writes it as `0xFFFF` in packets whose checksum it adds in software (`CSUM_MANGLED_0`). Both values mean zero in one's complement arithmetic (RFC 1624, section 3), so a receiver that adds up the segment accepts either.

The network start-up code in `Mac OS ROM` does not. In QEMU (`mac99`, `sungem`), it answered 8 of 8 segments sent with `0x0000`, but treated the same segments with `0xFFFF` like ones with a wrong checksum. Linux then repeats the identical packet, so the Mac waits for ever at the start-up picture and the server drops the session after about two minutes. This can happen once in about 65,000 packets, and a start needs thousands.

- **Not affected:** Open Transport in a running Mac OS 8.1 (Basilisk II over Ethernet) accepted both values.
- **Not known:** whether real Macs are affected. A network card that computes the checksum itself may write `0x0000`.
- **AfterTalk:** the server's data and answers are correct, and a program cannot choose a TCP checksum. `scripts/vm-lab/live_netboot_test.py` rewrites the value on the emulated network with an `nft` rule.

---

## 3. Mac OS 9.2.2 SLPv1/v2 Network Browser — Verified Wire Format & Runtime Behavior

Decompiling Mac OS 9.2.2 `SLPPlugin 1.1.5` (`SLPPlugin.pef`), `NSL UI Library 1.1.3` (`NSL_UI_Library.pef`), `Network Browser 2.0`, and `NBP Plugin 1.1.3` (`NBP_Plugin.pef`) establishes exact wire behavior:

1. **SLP Protocol Version & Header Validation (`FillOutSLPv2Header @ 0x10003f14`, `PassesSLPSanityCheck @ 0x10003fa0`):**
   - Mac OS 9.1 / 9.2.2 `SLPPlugin 1.1.5` is **strictly SLPv2 (RFC 2608)** on the wire (`Version = 2`). `PassesSLPSanityCheck` **explicitly rejects SLPv1 (`Version != 2`)** with error code `9` (`VERSION_NOT_SUPPORTED`). (Mac OS 8.5–8.6 shipped the earlier SLPv1 RFC 2165 plugin.)
   - **Strict `"en"` Language Tag check:** `PassesSLPSanityCheck` requires `langTagLen == 2` and `memcmp(langTag, "en", 2) == 0`; any other language tag is rejected with error `1` (`LANGUAGE_NOT_SUPPORTED`).
   - **Accepted Function-IDs:** `1` (`SrvRqst`), `2` (`SrvRply`), `4` (`SrvDeReg`), `5` (`SrvAck`), `8` (`DAAdvert`), `11` (`SAAdvert`), and Apple proprietary `0xFF` (`service:x-MacSLPInfo`).
   - **Unimplemented on Mac OS 9.2.2 SA:** `HandleServiceTypeRequest @ 0x100093ec` and `HandleAttributeRequest @ 0x1000957c` are stubs returning `0x10` — Mac OS 9.2.2 does **not** answer `SrvTypeRqst` or `AttrRqst`!
   - **Header Flags & MTU:** Multicast requests always set `REQUEST_MCAST` (`0x2000`, `SetMulticastBit @ 0x10004308`); replies exceeding `1400` bytes (`0x0578`, `net.slp.MTU`) truncate and set `OVERFLOW` (`0x8000`).

2. **UDP Port 427 Multicast vs Broadcast vs Directory Agent (`SendMulticastMessage @ 0x1000e910`, `SLPP 128`, `FigureOutDHCPConfigurationInfo @ 0x10005de0`):**
   - Every multicast TX and RX (`SLPv2Listener`, `NSLLookupServices`, `NSLLookupScopes`, `DAFinder`, `SendOutPublicDAAdvertisement`) uses **hardcoded `0xEFFFFFFD` (`239.255.255.253`) on UDP port `427` (`0x01AB`)** (loaded via PPC `lis r4, 0xF000; addi r4, r4, -3`). Zero references to `224.0.1.22` or `224.0.1.35` exist in Mac OS 9.2.2 `SLPPlugin 1.1.5`.
   - Default `SLPP 128` preferences: `net.slp.isBroadcastOnly=false`, `net.slp.DADetection=true`, `net.slp.multicastTTL=255`, `net.slp.MTU=1400`, `net.slp.RegistrationLifetime=10800`, `net.slp.locale=en`.
   - When `net.slp.isBroadcastOnly=true`, `SendMulticastMessage` calls `DoAddBroadcast()` and transmits to **`255.255.255.255:427`**.
   - **Active DA Discovery & DHCP Options 78/79:** `DAFinder` sends multicast `SrvRqst` for `"service:directory-agent"` (empty scope, `REQUEST_MCAST=1`), and `FigureOutDHCPConfigurationInfo` queries **DHCP Option 78 (`0x4E` = SLP Directory Agent)** and **Option 79 (`0x4F` = SLP Service Scope)** per RFC 2610.

3. **Service Type Strings, Scope Handling & URL Syntax (`SetUpAndStartLookupThreads @ 0x1001d598`, `ServiceTypeMatchesClique @ 0x10026a74`, `NSL_UI_Library` `MakeURLListNameFromURL @ 0x10012f6c`, `NBP_Plugin` `MakeGenericNBPURL @ 0x10002790`):**
   - **Exact Service Type on the Wire:** `NSL UI Library` passes bare scheme names (`"afp"`, `"ftp"`, `"http"`, `"https"`), and `SLPPlugin` sends **`"afp"` verbatim (NO `"service:"` prefix, NOT `"service:afpovertcp"`)** in `SrvRqst`!
   - Likewise, Mac OS 9.2.2 Personal File Sharing registers `afp://<ip>/?NAME=<server>`, from which `NSLGetServiceFromURL @ 0x1002328c` extracts `serviceType = "afp"`. `ServiceTypeMatchesClique @ 0x10026a74` performs an **exact length + byte match** against `"afp"` — it will **not** answer queries for `"service:afpovertcp"` or `"service:afp"`.
   - **Neighborhood / Scope Discovery:** When Network Browser opens `"Local Network"`, `SLPNeighborhoodSearchRequest::SetUpAndStartSAScopeLookup` sends multicast SLPv2 `SrvRqst` for **`"service:service-agent"`** with an **empty scope list (`""`)**, parses the comma-separated `ScopeList` from `SAAdvert` (`func = 11`), and maps `"DEFAULT"` ↔ `"Local Services"` (`STR# 128`). When browsing `"Local Network"` or `"Non-Named IP Services"`, `SetUpAndStartLookupThreads` maps the scope to **`"DEFAULT"`** (`0x100335F4`).
   - **URL Formats:**
     - **TCP/SLP (`SLPPlugin`):** `afp://<host>[:<port>]/?NAME=<percent-encoded-name>` (and optional `&ZONE=<zone>`).
     - **AppleTalk/NBP (`NBP Plugin` `MakeGenericNBPURL @ 0x10002790`):** translates NBP type `"AFPServer"` → `"afp"` and emits **`afp:/at/<hex-encoded-server>:<hex-encoded-zone>`** (`MakeURLListNameFromURL @ 0x10012f6c` extracts everything between `":/at/"` and `":"` as the display name).

---

## 4. Diff Table vs Current AfterTalk Implementation

### 4.1 NetBoot Server (`Sources/NetBootServer/` & `Sources/AFPServer/`)

| Area / Requirement | Verified Classic Mac Binary Behavior | AfterTalk File & Line | Status | Fix / Action Needed |
|---|---|---|---|---|
| **NetBoot 1.0 (`macnc`) option encapsulation** | `Mac OS ROM` (`FUN_0020c980`) & `NetBoot Desktop Admin` (`DecodeDHCP_Tags @ 0x1007980c`) read tags `230–239` (`0xE6–0xEF`) as **TOP-LEVEL DHCP options**, NOT inside Option 43 (`0x2B`). Option 43 is ignored by `Mac OS ROM`. | `Sources/NetBootServer/BOOTPWire.swift:1244-1474, 1875` (`MacNCOptions` encoded inside `.vendorSpecificInformation` Option 43) | **MISMATCH — FIX REQUIRED** | Emit tags `230, 232, 233, 234, 235, 237, 238, 239` as **top-level DHCP options**, not nested inside Option 43. |
| **Classic Mac OS 9 BSDP `SELECT` ACK (`kind == 0`)** | Open Firmware puts `SELECT` ACK in `/chosen/bsdp-response`; `Mac OS ROM` (`FUN_0020d234` + `FUN_0020c980`) switches to `bsdp-response` at offset 240 and reads **top-level DHCP options `230, 232, 233, 234, [235], 237, 238, [239]`**. It ignores Option 17 (`root-path`) and Option 43 tags `128/129/130`! | `Sources/NetBootServer/BOOTPWire.swift:1744-1792` (only sets Option 17 `afp://...` & Option 43 tags `128/129/130`) | **MISMATCH — FIX REQUIRED** | For `image.id.kind == .macOS9`, emit top-level DHCP options `230, 232, 233, 234, [235], 237, 238, [239]` in the BSDP `SELECT` ACK alongside Option 43 (`messageType=SELECT`, `selectedBootImageID`, `serverIdentifier`). |
| **`MacNCTag` numbers `230–239` & payload types** | `230=SERVER_VERS` (4B BE `0`), `231=SERVER_INFO`, `232=USER_NAME` (ASCII), `233=PASSWORD` (ASCII <=8B), `234=SSW_BOOT` (`AFPImagePath`), `235=SSW_PRIVATE` (`AFPImagePath`), `236=VM_FILE` (`AFPImagePath`), `237=MACOS_MACHINE_NAME` (ASCII), `238=SSW_SHADOW_BOOT` (`AFPImagePath`), `239=SSW_SHADOW_PRIVATE` (`AFPImagePath`). | `Sources/NetBootServer/BOOTPWire.swift:1244-1263, 1344-1379` (`230=clientVersion`, `232=serverVersion`, `233=serverInfo`, `235=shadow`, `236=clientName`, `237=MacNCAFPAuth`, `238/239=ASCII filenames`, `231` missing) | **MISMATCH — FIX REQUIRED** | Replace `MacNCTag` enum, remove fabricated `MacNCAFPAuth`, use separate ASCII tags `232` (username) & `233` (password), move machine name to `237`, use `AFPImagePath` for `234/235/236/238/239` (with boot shadow in `238`, NOT `235`!). |
| **`MacNCAFPPath` binary layout** | `[4B IP][2B Port][1B volLen][volName][4B dirID][1B pathType=0x02][1B pathLen][NUL-sep path]` (`TakeApartFilenameTags @ 0x0020c788`, `CopyAFPPath @ 0x100795e8`, sample packet `@ 0xB0CF0`). | `Sources/NetBootServer/BOOTPWire.swift:1299-1341` (prepends bogus `0x00` addressType byte at offset 0 AND omits `0x02` AFP PathType byte between `dirID` and `pathLen`!) | **MISMATCH — FIX REQUIRED** | Remove leading `0x00` byte; insert `0x02` (`kFPLongName`) between 4B `directoryID` and 1B `pathLen`. |
| **Classic `.nbi` `NBImageInfo.plist` keys (`SharedImage` / `PrivateImage`)** | Official Apple `MacOS92Default.nbi/NBImageInfo.plist` uses `SharedImage = "NetBoot HD.img"`, `PrivateImage = "Applications HD.img"`, `Type = "Classic"` — NO `RootPath` key! | `Sources/NetBootServer/NetBootImageManager.swift:298-334` (only checks `RootPath`; falls back to alphabetical scan, picking `"Applications HD.img"` over `"NetBoot HD.img"`!) | **MISMATCH — FIX REQUIRED** | Parse `SharedImage` (before `RootPath`/fallback) and `PrivateImage` in `inspectImageDirectory`; never pick `Applications HD.img` as the boot system image. |
| **AFP UAM & credentials for `.LANDisk`** | `Mac OS ROM` hardcodes UAM `"Cleartxt Passwrd"` (`0x1064DB`); `.LANDisk` (`afp_login @ 0x10002840`) sends `FPLogin("AFP2.2", "Cleartxt Passwrd", user, pass)` directly to port 548 without `FPGetSrvrInfo` or guest fallback. | `Sources/NetBootServer/NetBootImageManager.swift:473-487` (default `afpUsername=""` advertises ONLY `"No User Authent"`, omitting `"Cleartxt Passwrd"`) | **MISMATCH — FIX REQUIRED** | Always enable `"Cleartxt Passwrd"` and supply a default NetBoot AFP account (e.g. `netboot`/`netboot` <=8 chars) in tags `232`/`233` when serving Classic Mac OS 9 clients. |
| **AFP FinderInfo `'dimg'` file type on `.img` & shadow files** | `.LANDisk` (`.OpenImageFile @ 0x10001f08`) calls `FPGetForkParms(FinderInfo)` and **aborts mount** if HFS File Type != `'dimg'` (`0x64696D67`) on EITHER shared `.img` or shadow `.img`! | `Sources/NetBootServer/NetBootImageManager.swift:239-247` & `Sources/AFPServer/AFPServerVolume.swift:61` (fresh sparse `shadow.img` has 32 zero bytes FinderInfo, not `'dimg'`) | **MISMATCH — FIX REQUIRED** | Set HFS FinderInfo type `'dimg'` (creator `'ddsk'`) on provisioned shadow `.img` files (and synthesize `'dimg'` fallback for `.img`/`.dmg` files without FinderInfo in NetBoot AFP volume). |
| **`.LANDisk` single AFP session / TCP port 548** | `.LANDisk` (`afp_login @ 0x10002840`) hardcodes TCP port `548` (`0x224`) and reuses a single session for shared + shadow images on the same server IP (`GetSession @ 0x10001c54`). | `Sources/NetBootServer/NetBootImageManager.swift:377, 466` (default port `548`, single `AFPServerCore` serving both volumes) | **MATCH** | Note in docs/UI that Classic Mac OS 9 NetBoot requires AFP on TCP port `548` (non-548 ports are ignored by `.LANDisk`). |
| **BSDP `AAPLBSDPC` `LIST` / `SELECT` Option 43 sub-options 1–11 & ProxyDHCP `yiaddr=0.0.0.0`** | Verified against `Startup Disk 9.2.6` (`FUN_1001b5d4`, `FUN_1001b7cc`, `FUN_1001a174`, `FUN_1001a278`): Option 53 `DHCPINFORM`/`DHCPACK`, Option 54, Option 60 `AAPLBSDPC`, Option 43 tags `1, 2 (0x0101), 3, 4, 5 (replyPort), 7, 8, 9, 10`, `yiaddr=0.0.0.0`. | `Sources/NetBootServer/BOOTPWire.swift:640-795, 1645-1792` | **MATCH** (with 1 chunking caveat) | Minor fix: `BOOTPPacket.encode()` (`BOOTPWire.swift:481-492`) raw-splits >255B Option 43 at byte 255; `Startup Disk` (`FUN_1001a174`) parses each Option 43 independently without RFC 3396 concatenation, so multi-chunk Option 43 must split only on sub-option boundaries. |
| **TFTP `OACK` (`blksize`, `tsize`, `timeout`) & `Mac OS ROM` serving** | Open Firmware TFTP client sends `RRQ` (`octet`, optional `blksize`/`tsize`), expects `OACK` -> `ACK(0)` -> `DATA(1..N)` or immediate `DATA(1)` when no options, ephemeral server TID, spaces in `"Mac OS ROM"`. | `Sources/NetBootServer/TFTPWire.swift:361-418, 535-650` & `TFTPServer.swift:175-315` | **MATCH** | Compliant with RFC 1350/2347/2348/2349 and Classic Mac Open Firmware. |

---

### 4.2 SLPv1/v2 Network Browser (`Sources/AppleTalkCore/SLP/`)

| Area / Requirement | Verified Mac OS 9.2.2 Binary Behavior | AfterTalk File & Line | Status | Fix / Action Needed |
|---|---|---|---|---|
| **SLPv2 wire header, flags (`0x2000` `REQUEST_MCAST`, `0x8000` `OVERFLOW`), MTU `1400`, `"en"` lang tag** | `SLPPlugin 1.1.5` (`FillOutSLPv2Header @ 0x10003f14`, `PassesSLPSanityCheck @ 0x10003fa0`) is strictly SLPv2, requires 2-byte `"en"` lang tag, MTU `1400` (`0x578`), `REQUEST_MCAST=0x2000`. | `Sources/AppleTalkCore/SLP/SLPProtocol.swift` & `Sources/AppleTalkCore/SLP/SLPCodec.swift` | **MATCH** | Fully compliant with Mac OS 9.2.2 `SLPPlugin 1.1.5` strict checks. |
| **UDP 427 multicast `239.255.255.253` (SLPv2) & `224.0.1.22` (SLPv1)** | `SLPPlugin 1.1.5` (`0x10006534..0x1001f59c`) uses `239.255.255.253:427` (`0xEFFFFFFD`) for all SLPv2 multicast TX/RX (plus optional `255.255.255.255:427` if `isBroadcastOnly=true`). | `Sources/AppleTalkCore/SLP/SLPServiceAgent.swift:287-333, 558-580` | **MATCH** | Joins both `224.0.1.22` (Mac OS 8.5–8.6 SLPv1) and `239.255.255.253` (Mac OS 9.x SLPv2) with `SO_BROADCAST`. |
| **Service type queried/registered by Mac OS 9.2.2 (`"afp"` bare, NOT `"service:afpovertcp"`)** | `NSL UI Library` + `SLPPlugin` (`SetUpAndStartLookupThreads @ 0x1001d598`, `ServiceTypeMatchesClique @ 0x10026a74`) query and register bare `"afp"` (`afp://<ip>/?NAME=<name>`). | `Sources/AppleTalkCore/SLP/SLPServiceResponder.swift` & `SLPUserAgent.swift:120-135` | **MATCH** | SA answers `"afp"` with `afp://.../?NAME=...` and `"service:afpovertcp"` with `service:afpovertcp://...`; UA queries both `"service:afpovertcp"` and `"afp"`. |
| **SLPv2 SA Discovery (`SrvRqst("service:service-agent")` -> `SAAdvert`) & `"DEFAULT"` scope** | `SLPPlugin` (`MakeDiscoveryRequest @ 0x100032c4`, `ParseOutScopesFromServiceAdvertisement @ 0x1001bad0`) sends empty-scope `SrvRqst("service:service-agent")` and reads `ScopeList` from `SAAdvert` (`func=11`), mapping `"DEFAULT"` ↔ `"Local Services"`. | `Sources/AppleTalkCore/SLP/SLPServiceResponder.swift` | **MATCH** | Permits empty scope on `service:service-agent` and replies with valid `SAAdvert` (`DEFAULT`). |
| **AppleTalk NSL URL format (`afp:/at/<server>:<zone>`) & TCP URL (`afp://<ip>/?NAME=<name>`)** | `NBP Plugin` (`MakeGenericNBPURL @ 0x10002790`) emits `afp:/at/<hexServer>:<hexZone>`; `NSL UI Library` (`MakeURLListNameFromURL @ 0x10012f6c`) extracts name before `:` for `:/at/` and after `://` or `?NAME=` for TCP URLs. | `Sources/AppleTalkCore/SLP/SLPServiceURL.swift` | **MATCH** | Exact match on both `afp://.../?NAME=...` and `afp:/at/<server>:<zone>` ordering & MacRoman percent-decoding. |
| **SLPv1 `SrvRqst` default scope encoding in `SLPUserAgent`** | RFC 2165 (Mac OS 8.5–8.6 SLPv1) uses empty scope `""` (`afp///`) for unscoped default queries; `"DEFAULT"` was introduced in SLPv2 (RFC 2608). | `Sources/AppleTalkCore/SLP/SLPUserAgent.swift:402-409, 449-456` (passes `["DEFAULT"]` verbatim into SLPv1 `SrvRqst`, unlike line 309 `discoverServiceTypes` which maps `["DEFAULT"] -> []`!) | **MISMATCH — FIX REQUIRED** | Map `scopes == ["DEFAULT"]` to `[]` for SLPv1 `SrvRqst` in `executeUDPDiscovery` and `executeBusDiscovery`, matching `discoverServiceTypes:309`. |
| **SLPv1 service-specific multicast (`224.0.1.35 + hash`) & broadcast fallback in `SLPUserAgent`** | `SLPPlugin` supports `255.255.255.255:427` broadcast fallback; RFC 2165 §3.6.2 SAs may listen on `224.0.1.35 + v1ServiceHash(type)`. | `Sources/AppleTalkCore/SLP/SLPUserAgent.swift:361-376, 448-460` (UA only sends SLPv1 to `224.0.1.22`, no service-specific group or broadcast fallback) | **MISSING** | Optional enhancement: also transmit SLPv1 `SrvRqst` to `v1ServiceSpecificMulticastAddress(for:)` and support optional `255.255.255.255:427` broadcast fallback. |
| **SLP Directory Agent (`DAAdvert` `func=8`, `SrvReg` `func=3`, `SrvDeReg` `func=4`, `SrvAck` `func=5`)** | `SLPPlugin 1.1.5` (`DAFinder`, `DAInterrogator`, `HandleDAAdvertisement`, DHCP Options 78/79) actively discovers DAs via `SrvRqst("service:directory-agent")`, registers with DAs via `SrvReg`, and queries DAs via unicast UDP/TCP. | `Sources/AppleTalkCore/SLP/SLPCodec.swift` (`SLPCodec` only implements `SrvRqst/SrvRply/AttrRqst/AttrRply/SrvTypeRqst/SrvTypeRply/SAAdvert`; no `DAAdvert`/`SrvReg`/`SrvDeReg`/`SrvAck`) | **MISSING** | Non-blocking on local LAN (multicast SA discovery works out-of-the-box with Mac OS 9.2.2), but needed if operating on routed networks with an Apple/OpenSLP Directory Agent. |
| **Mac OS 9.2.2 SA lacks `AttrRqst`/`SrvTypeRqst` support** | `SLPPlugin 1.1.5` stubs `HandleAttributeRequest` & `HandleServiceTypeRequest` (`0x100093ec`, `0x1000957c`, returning `0x10`). | `Sources/AppleTalkCore/SLP/SLPUserAgent.swift:253-274` | **MATCH** | Safe: AfterTalk UA only issues `AttrRqst` if `?NAME=` is absent from the URL, and gracefully ignores empty/failed `AttrRply`. |
